-- Daily OK: Retry check-in prompts that failed, not only unconfirmed ones.
-- Migration: 00057_retry_failed_notifications (story TOP-006)
--
-- WHY
-- retry_undelivered_notifications selected status 'sent' only, so a prompt that
-- was never accepted by APNs or FCM was the one kind that was never retried. It
-- also kept prompting after the receiver had answered.
--
-- WHAT CHANGES
--   * retry_undelivered_notifications(): same signature, schedule, cap
--     (max_retries) and two-hour window. Now also picks up 'failed' rows, only
--     for a request that is still pending, and one chain per prompt.
--   * unreached_requests: one row per request nobody in the family could be
--     alerted about, so the edge function reports each request once.
--
-- WHO RETRIES WHAT
-- dispatch_outbox (00056) resends a call the edge function did not complete
-- (503, timeout). This function resends a prompt the edge function completed but
-- the device did not get. A row is left alone while the outbox still has that
-- prompt open. Escalation and alert rows never belong here: this function can
-- only send a check-in prompt, and the outbox already resends escalation steps.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): one function body replaced with an
-- identical signature, one new table, one index swapped for a wider one. Works
-- with edge functions deployed before or after it. Safe to replay.

BEGIN;

CREATE TABLE IF NOT EXISTS unreached_requests (
    checkin_request_id UUID PRIMARY KEY REFERENCES checkin_requests(id) ON DELETE CASCADE,
    reported_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- RLS on with no policy, and no table grants either: server-side only.
ALTER TABLE unreached_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE unreached_requests FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON TABLE unreached_requests TO service_role;

-- The old partial index covers status 'sent' only and nothing else uses it.
CREATE INDEX IF NOT EXISTS idx_notification_log_retry_due
    ON notification_log(next_retry_at)
    WHERE next_retry_at IS NOT NULL AND delivery_confirmed_at IS NULL;
DROP INDEX IF EXISTS idx_notification_log_retry;

CREATE OR REPLACE FUNCTION retry_undelivered_notifications()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    rec RECORD;
BEGIN
    FOR rec IN
        SELECT nl.id AS log_id, nl.user_id, nl.retry_count, cr.family_id
        FROM notification_log nl
        JOIN checkin_requests cr ON cr.id = nl.checkin_request_id
        WHERE nl.type = 'checkin_reminder'
          AND nl.status IN ('sent', 'failed')
          AND nl.delivery_confirmed_at IS NULL
          AND nl.next_retry_at IS NOT NULL
          AND nl.next_retry_at <= NOW()
          AND nl.retry_count < nl.max_retries
          -- Only retry notifications from the last 2 hours
          AND nl.sent_at > NOW() - INTERVAL '2 hours'
          AND cr.status = 'pending'
          -- Snoozing is an answer of sorts: they have seen the prompt.
          AND (cr.snoozed_until IS NULL OR cr.snoozed_until <= NOW())
          -- A retry goes to every device the person has, so one row per prompt
          -- is enough: the newest, and none once any of them was confirmed.
          AND NOT EXISTS (
              SELECT 1 FROM notification_log other
              WHERE other.checkin_request_id = nl.checkin_request_id
                AND other.user_id = nl.user_id
                AND other.type = nl.type
                AND (other.delivery_confirmed_at IS NOT NULL
                     OR (other.next_retry_at IS NOT NULL
                         AND (other.sent_at, other.id) > (nl.sent_at, nl.id)))
          )
          -- The outbox may be about to send this prompt itself. A healthy sweep
          -- settles a row within a few minutes of it falling due; past that it
          -- has stopped, and must not hold retries back for good.
          -- The sweep also waits for a snooze to end, so count from there.
          AND NOT EXISTS (
              SELECT 1 FROM dispatch_outbox o
              WHERE o.checkin_request_id = nl.checkin_request_id
                AND o.path = '/send-checkin-notification'
                AND o.status IN ('sent', 'retry')
                AND GREATEST(COALESCE(o.next_attempt_at, o.last_sent_at), cr.snoozed_until)
                    > NOW() - INTERVAL '5 minutes'
          )
        FOR UPDATE OF nl SKIP LOCKED
    LOOP
        -- Update retry count and next retry time (exponential backoff: 2, 4, 8 min)
        UPDATE notification_log
        SET retry_count = rec.retry_count + 1,
            next_retry_at = NOW() + ((2 * POWER(2, rec.retry_count)) || ' minutes')::interval
        WHERE id = rec.log_id;

        PERFORM post_dispatch(
            '/send-checkin-notification',
            jsonb_build_object(
                'receiver_id', rec.user_id,
                'family_id', rec.family_id,
                'type', 'scheduled',
                'is_retry', true,
                'notification_log_id', rec.log_id
            )
        );
    END LOOP;
END;
$$;

-- Only pg_cron calls it.
REVOKE EXECUTE ON FUNCTION retry_undelivered_notifications() FROM PUBLIC, anon, authenticated;

COMMIT;
