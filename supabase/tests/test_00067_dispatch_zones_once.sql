-- TOP-023: dispatch reads the time zone list once per run, and still prompts the
-- same people, at the same times, with the same windows. Text and solo receivers
-- are in test_00064_text_checkins.sql and test_solo_family_mode.sql.

-- Count the reads. dispatch has no search_path of its own, so a view found ahead
-- of the catalog's stands in for it, in the function and in is_valid_timezone().
CREATE SCHEMA spy;
CREATE SEQUENCE spy.reads;
CREATE FUNCTION spy.zones() RETURNS SETOF pg_catalog.pg_timezone_names LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    PERFORM nextval('spy.reads');
    RETURN QUERY SELECT * FROM pg_catalog.pg_timezone_names;
END $$;
CREATE VIEW spy.pg_timezone_names AS SELECT * FROM spy.zones();
CREATE FUNCTION pg_temp.reads() RETURNS BIGINT LANGUAGE sql AS
$$ SELECT CASE WHEN is_called THEN last_value ELSE 0 END FROM spy.reads $$;

CREATE TABLE pg_temp.expected (receiver_id UUID, label TEXT, slot TEXT, due BOOLEAN);

-- p_at is the local time in p_zone, or in New York when p_zone is not a zone.
CREATE FUNCTION pg_temp.receiver(p_label TEXT, p_zone TEXT, p_due BOOLEAN, p_slot TEXT DEFAULT NULL,
                                 p_set TEXT DEFAULT 'is_active = TRUE') RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
    v_owner UUID := gen_random_uuid(); v_user UUID := gen_random_uuid(); v_family UUID; v_member UUID;
    v_local TIMESTAMP := NOW() AT TIME ZONE
        CASE WHEN p_zone IN (SELECT name FROM pg_catalog.pg_timezone_names) THEN p_zone ELSE 'America/New_York' END;
BEGIN
    INSERT INTO auth.users (id, email) VALUES (v_owner, v_owner || '@example.test'), (v_user, v_user || '@example.test');
    INSERT INTO families (name, owner_id) VALUES ('Test', v_owner) RETURNING id INTO v_family;
    INSERT INTO family_members (family_id, user_id, role, status)
    VALUES (v_family, v_user, 'receiver', 'active') RETURNING id INTO v_member;
    INSERT INTO receiver_settings (family_member_id) VALUES (v_member) ON CONFLICT (family_member_id) DO NOTHING;
    UPDATE receiver_settings
    SET checkin_time = date_trunc('minute', v_local)::time, timezone = p_zone,
        quiet_hours_start = NULL, quiet_hours_end = NULL
    WHERE family_member_id = v_member;
    EXECUTE format('UPDATE receiver_settings SET %s WHERE family_member_id = %L',
        replace(replace(p_set, ':now', to_char(v_local, 'HH24:MI')), ':dow', lower(to_char(v_local, 'Dy'))), v_member);
    INSERT INTO pg_temp.expected VALUES (v_user, p_label, replace(p_slot, ':now', to_char(v_local, 'HH24:MI')), p_due);
END $$;

SELECT pg_temp.receiver('zone ' || z, z, TRUE)
FROM unnest(ARRAY['UTC', 'America/Chicago', 'Asia/Kolkata', 'Pacific/Kiritimati', 'Etc/GMT+12', 'America/New_York']) z;
SELECT pg_temp.receiver('unknown zone means New York', 'Mars/Olympus', TRUE);
SELECT pg_temp.receiver('so does one in the wrong case', 'america/chicago', TRUE);
SELECT pg_temp.receiver('not due', 'Asia/Tokyo', FALSE, NULL, $$checkin_time = checkin_time + INTERVAL '3 hours'$$);
SELECT pg_temp.receiver('paused', 'UTC', FALSE, NULL, 'schedule_paused = TRUE');
SELECT pg_temp.receiver('off', 'UTC', FALSE, NULL, 'is_active = FALSE');
SELECT pg_temp.receiver('quiet hours', 'Asia/Kolkata', FALSE, NULL,
    $$quiet_hours_start = checkin_time, quiet_hours_end = checkin_time + INTERVAL '1 hour'$$);
SELECT pg_temp.receiver('one of two windows', 'Asia/Kolkata', TRUE, ':now', $$schedule_type = 'custom',
    custom_schedule = jsonb_build_object('multiTimes', jsonb_build_object(':dow',
        jsonb_build_array(':now', to_char(checkin_time + INTERVAL '3 hours', 'HH24:MI'))))$$);
SELECT pg_temp.receiver('a day off', 'UTC', FALSE, NULL, $$schedule_type = 'custom', custom_schedule = '{}'$$);
SELECT pg_temp.receiver('a broken schedule stops only itself', 'UTC', FALSE, NULL,
    $$schedule_type = 'custom', custom_schedule = '{":dow": "nonsense"}'$$);
SELECT pg_temp.receiver('subscription ended', 'UTC', FALSE);
UPDATE families SET subscription_status = 'expired', subscription_expires_at = NOW() - INTERVAL '30 days'
WHERE id = (SELECT family_id FROM family_members JOIN pg_temp.expected ON receiver_id = user_id WHERE label = 'subscription ended');

SET LOCAL search_path = spy, pg_catalog, public;
DO $$ BEGIN
    PERFORM public.is_valid_timezone('UTC');
    ASSERT pg_temp.reads() = 1, 'the spy sees a read';
    ASSERT public.undispatched_checkins() = (SELECT COUNT(*) FROM pg_temp.expected WHERE due),
        'the heartbeat counts the same people as due';
    PERFORM setval('spy.reads', 1, FALSE);
    PERFORM public.dispatch_scheduled_checkins();
    ASSERT pg_temp.reads() = 1, format('%s reads of the zone list in one run', pg_temp.reads());
END $$;
SET LOCAL search_path = public;

DO $$
DECLARE v TEXT;
BEGIN
    SELECT string_agg(format('%s: due %s, got %s', e.label, e.due, COALESCE(cr.slot_key, cr.id::text, 'nothing')), '; ') INTO v
    FROM pg_temp.expected e
    LEFT JOIN checkin_requests cr ON cr.receiver_id = e.receiver_id
    WHERE (cr.id IS NOT NULL) <> e.due OR cr.slot_key IS DISTINCT FROM e.slot;
    ASSERT v IS NULL, v;
    ASSERT (SELECT COUNT(*) FROM net.sent s JOIN pg_temp.expected e ON e.receiver_id = (s.body->>'receiver_id')::uuid
            WHERE e.due AND s.url LIKE '%/send-checkin-notification' AND s.body->>'type' = 'scheduled'
              AND s.body->>'slot_key' IS NOT DISTINCT FROM e.slot) = (SELECT COUNT(*) FROM pg_temp.expected WHERE due);
    ASSERT (SELECT COUNT(*) FROM net.sent) = (SELECT COUNT(*) FROM pg_temp.expected WHERE due), 'nobody else';
    ASSERT undispatched_checkins() = 0;
    PERFORM dispatch_scheduled_checkins();
    ASSERT (SELECT COUNT(*) FROM net.sent) = (SELECT COUNT(*) FROM pg_temp.expected WHERE due), 'and once each';
END $$;
