import { supabaseAdmin } from "./supabase.ts";
import { logError } from "./logger.ts";

/**
 * The limit on wrong pairing codes. /redeem-code and /preview-invite both look codes
 * up, so they count towards the same one.
 */

// Failed attempts allowed per user in the lockout window. Mirrors
// pairing_code_retry_after() (00054).
const MAX_FAILED_ATTEMPTS = 10;
const LOCKOUT_WINDOW_MS = 15 * 60 * 1000;

// Used only while the durable lockout is unavailable (this build deployed
// before 00054 ran, or the table is unreachable), so guessing is never
// unlimited. Per process and reset on restart, as before 00054.
const memoryFailures = new Map<string, number[]>();

function memoryRetryAfter(userId: string): number {
  const now = Date.now();
  const recent = (memoryFailures.get(userId) ?? []).filter((t) => now - t < LOCKOUT_WINDOW_MS);
  memoryFailures.set(userId, recent);
  if (recent.length < MAX_FAILED_ATTEMPTS) return 0;
  return Math.ceil((recent[0] + LOCKOUT_WINDOW_MS - now) / 1000);
}

function memoryRecordFailure(userId: string): number {
  const recent = memoryFailures.get(userId) ?? [];
  recent.push(Date.now());
  memoryFailures.set(userId, recent);
  return recent.length;
}

export function attemptsRemaining(failures: number): number {
  return Math.max(0, MAX_FAILED_ATTEMPTS - failures);
}

/** The answer for someone who has to wait, or null when they may try a code. */
export async function lockedOut(userId: string, ip: string | null): Promise<Response | null> {
  const retryAfterSeconds = await retryAfter(userId, ip);
  if (retryAfterSeconds <= 0) return null;
  return new Response(
    JSON.stringify({
      error: "Too many failed attempts. Please try again later.",
      locked: true,
      retryAfterSeconds,
    }),
    {
      status: 429,
      headers: { "Content-Type": "application/json", "Retry-After": String(retryAfterSeconds) },
    },
  );
}

/**
 * Seconds until this caller may try again; 0 when allowed. If the durable
 * lockout is unavailable, falls back to the in-memory one rather than to no
 * limit at all.
 */
async function retryAfter(userId: string, ip: string | null): Promise<number> {
  const { data, error } = await supabaseAdmin.rpc("pairing_code_retry_after", {
    p_user_id: userId,
    p_ip: ip,
  });
  if (error) {
    logError("pairing_code_retry_after failed; using in-memory lockout", error, {
      userId,
    });
    return memoryRetryAfter(userId);
  }
  return typeof data === "number" ? data : 0;
}

/**
 * Record an attempt. Returns this user's failures in the lockout window
 * (including this one) so the response can say how many tries are left.
 */
export async function recordAttempt(userId: string, ip: string | null, succeeded: boolean): Promise<number> {
  const { error } = await supabaseAdmin
    .from("pairing_code_attempts")
    .insert({ user_id: userId, ip, succeeded });
  if (succeeded) {
    memoryFailures.delete(userId);
    return 0;
  }
  if (error) {
    logError("Failed to record pairing-code attempt", error, { userId });
    return memoryRecordFailure(userId);
  }

  const since = new Date(Date.now() - LOCKOUT_WINDOW_MS).toISOString();
  const { count } = await supabaseAdmin
    .from("pairing_code_attempts")
    .select("id", { count: "exact", head: true })
    .eq("user_id", userId)
    .eq("succeeded", false)
    .gte("created_at", since);
  return count ?? 1;
}

/** The caller's IP as reported by the edge proxy (Cloudflare, then Traefik). */
export function clientIp(req: Request): string | null {
  const cf = req.headers.get("CF-Connecting-IP");
  if (cf) return cf.trim();
  const real = req.headers.get("X-Real-IP");
  if (real) return real.trim();
  const fwd = req.headers.get("X-Forwarded-For");
  if (fwd) return fwd.split(",")[0].trim();
  return null;
}
