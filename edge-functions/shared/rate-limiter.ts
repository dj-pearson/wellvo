/**
 * In-memory rate limiter for edge function endpoints.
 * Uses a sliding window counter per user+endpoint key.
 */

interface RateLimitEntry {
  count: number;
  windowStart: number;
}

const store = new Map<string, RateLimitEntry>();

// Clean up expired entries every 5 minutes
setInterval(() => {
  const now = Date.now();
  for (const [key, entry] of store) {
    if (now - entry.windowStart > 120_000) {
      store.delete(key);
    }
  }
}, 300_000);

// Per-endpoint limits (requests per minute)
const ENDPOINT_LIMITS: Record<string, number> = {
  "/invite-receiver": 5,
  "/text-receiver": 10,
  "/on-demand-checkin": 10,
  "/redeem-code": 5, // Stricter limit: 6-digit code = 1M combinations
  "/preview-invite": 5, // Looks codes up too
  // Admin blog: blog_status + list_posts poll at 5s intervals during a
  // generation, which can run 60–120s. Raised from 10 → 90 so the poll
  // never trips the limiter. Actual AI calls are expensive but infrequent
  // (user-initiated, returns 202 almost immediately).
  "/admin-blog-ai": 90,
  "/admin-blog": 60,
  // Social webhook fires external Make scenarios — moderate limit
  "/admin-social": 30,
};

const DEFAULT_LIMIT = 30; // requests per minute
const WINDOW_MS = 60_000; // 1 minute

// Service role rate limits (separate from user limits)
const SERVICE_ROLE_GLOBAL_LIMIT = 200; // requests per minute across all endpoints
const SERVICE_ROLE_KEY = "__service_role__";

/**
 * Routes called only by pg_cron, with the service role key. server.ts uses this
 * same set to refuse every other caller.
 */
export const PG_CRON_ROUTES: ReadonlySet<string> = new Set([
  "/send-checkin-notification",
  "/escalation-tick",
  "/send-digest",
  "/invite-nudge",
  "/member-left",
]);

/**
 * Requests per minute, per pg_cron route.
 *
 * pg_cron sends one request per receiver, all within a second or two of the
 * minute, so the peak is however many receivers share a check-in time. Sized for
 * 1,000 of them, times three: the prompt, a resend by the dispatch outbox
 * (migration 00056) and an unconfirmed-delivery retry (00012) can share a
 * minute. Finite so a leaked key or a runaway job is still bounded. Requests over
 * the limit get a 429, which the outbox resends.
 */
export const PG_CRON_ROUTE_LIMIT = 3000;

export interface RateLimitResult {
  allowed: boolean;
  retryAfterSeconds?: number;
}

function countRequest(key: string, limit: number, now: number): RateLimitResult {
  const entry = store.get(key);

  if (!entry || now - entry.windowStart >= WINDOW_MS) {
    // New window
    store.set(key, { count: 1, windowStart: now });
    return { allowed: true };
  }

  if (entry.count >= limit) {
    const retryAfterSeconds = Math.ceil((entry.windowStart + WINDOW_MS - now) / 1000);
    return { allowed: false, retryAfterSeconds };
  }

  entry.count++;
  return { allowed: true };
}

/**
 * Check rate limit for a given user ID and endpoint path.
 * Returns { allowed: true } if within limits, or { allowed: false, retryAfterSeconds } if exceeded.
 */
export function checkRateLimit(userId: string, endpoint: string): RateLimitResult {
  const limit = ENDPOINT_LIMITS[endpoint] ?? DEFAULT_LIMIT;
  const key = `${userId}:${endpoint}`;
  return countRequest(key, limit, Date.now());
}

/**
 * Check rate limit for service role requests.
 * Uses a global limit across all endpoints to prevent abuse of a leaked service role key.
 * pg_cron routes are counted per route against PG_CRON_ROUTE_LIMIT instead, outside
 * the global count, so a busy check-in minute and other service calls can't starve
 * each other.
 */
export function checkServiceRoleRateLimit(endpoint: string): RateLimitResult {
  const now = Date.now();

  if (PG_CRON_ROUTES.has(endpoint)) {
    return countRequest(`${SERVICE_ROLE_KEY}:${endpoint}`, PG_CRON_ROUTE_LIMIT, now);
  }

  // Global service role limit
  const globalKey = `${SERVICE_ROLE_KEY}:__global__`;
  const globalEntry = store.get(globalKey);

  if (!globalEntry || now - globalEntry.windowStart >= WINDOW_MS) {
    store.set(globalKey, { count: 1, windowStart: now });
  } else if (globalEntry.count >= SERVICE_ROLE_GLOBAL_LIMIT) {
    const retryAfterSeconds = Math.ceil((globalEntry.windowStart + WINDOW_MS - now) / 1000);
    return { allowed: false, retryAfterSeconds };
  } else {
    globalEntry.count++;
  }

  // Per-endpoint service role limit
  const endpointKey = `${SERVICE_ROLE_KEY}:${endpoint}`;
  const endpointLimit = ENDPOINT_LIMITS[endpoint] ? ENDPOINT_LIMITS[endpoint] * 4 : DEFAULT_LIMIT * 2;
  return countRequest(endpointKey, endpointLimit, now);
}
