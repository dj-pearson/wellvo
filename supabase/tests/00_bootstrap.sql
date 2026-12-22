-- Test-only stand-ins for what self-hosted Supabase provides, so the real
-- migrations can run on a plain Postgres. Never run this against a real
-- database; run-migration-tests.sh only applies it to a database it created.
DO $$
DECLARE r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', r);
        END IF;
    END LOOP;
END $$;
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;

CREATE SCHEMA auth;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
CREATE TABLE auth.users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    email TEXT, phone TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::jsonb,
    raw_app_meta_data JSONB DEFAULT '{}'::jsonb,
    email_confirmed_at TIMESTAMPTZ, phone_confirmed_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT NOW(), updated_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE TABLE auth.identities (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_id TEXT, user_id UUID REFERENCES auth.users(id) ON DELETE CASCADE,
    identity_data JSONB, provider TEXT, last_sign_in_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT NOW(), updated_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (provider_id, provider)
);
CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS
$$ SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::uuid $$;
CREATE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS
$$ SELECT COALESCE(NULLIF(current_setting('request.jwt.claim.role', TRUE), ''), current_user::text) $$;

-- pg_cron: records jobs, never runs them. Tests call the functions directly.
-- As in the real one, a job belongs to a role, its name is unique per role, and
-- only superusers see the jobs of others.
CREATE SCHEMA cron;
CREATE TABLE cron.job (
    jobid BIGSERIAL PRIMARY KEY, jobname TEXT, schedule TEXT, command TEXT,
    active BOOLEAN DEFAULT TRUE, username TEXT NOT NULL DEFAULT current_user,
    UNIQUE (jobname, username)
);
ALTER TABLE cron.job ENABLE ROW LEVEL SECURITY;
CREATE POLICY cron_job_policy ON cron.job USING (username = current_user);
CREATE FUNCTION cron.schedule(p_name TEXT, p_schedule TEXT, p_command TEXT) RETURNS BIGINT
LANGUAGE sql AS $$
    INSERT INTO cron.job (jobname, schedule, command) VALUES (p_name, p_schedule, p_command)
    ON CONFLICT (jobname, username) DO UPDATE SET schedule = EXCLUDED.schedule, command = EXCLUDED.command
    RETURNING jobid $$;
CREATE FUNCTION cron.unschedule(p_name TEXT) RETURNS BOOLEAN LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM cron.job WHERE jobname = p_name AND username = current_user;
    IF NOT FOUND THEN RAISE EXCEPTION 'could not find valid entry for job ''%''', p_name; END IF;
    RETURN TRUE;
END $$;

-- pg_net: queued requests land in net.sent so tests can assert on them. Tests
-- play the server's part by inserting into net._http_response.
CREATE SCHEMA net;
CREATE TABLE net.sent (
    id BIGSERIAL PRIMARY KEY, url TEXT, body JSONB, headers JSONB, params JSONB,
    timeout_milliseconds INT, created TIMESTAMPTZ DEFAULT clock_timestamp()
);
CREATE TABLE net._http_response (
    id BIGINT, status_code INT, content_type TEXT, headers JSONB, content TEXT,
    timed_out BOOLEAN, error_msg TEXT, created TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE FUNCTION net.http_post(
    url TEXT, body JSONB DEFAULT '{}'::jsonb, params JSONB DEFAULT '{}'::jsonb,
    headers JSONB DEFAULT '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds INT DEFAULT 5000
) RETURNS BIGINT LANGUAGE sql AS $$
    INSERT INTO net.sent (url, body, headers, params, timeout_milliseconds)
    VALUES (url, body, headers, params, timeout_milliseconds) RETURNING id $$;
