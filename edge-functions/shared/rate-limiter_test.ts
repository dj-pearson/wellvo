import { assert, assertEquals } from "std/assert/mod.ts";
import {
  checkRateLimit,
  checkServiceRoleRateLimit,
  PG_CRON_ROUTE_LIMIT,
  PG_CRON_ROUTES,
} from "./rate-limiter.ts";

// TOP-002. pg_cron prompts every receiver sharing a check-in time in the same
// second. At 60 a minute per route, the 61st got a 429 nobody read.

// The limiter's store is module state, so each test runs at its own hour, which
// puts every key in a fresh window, and holds the clock still while it counts.
let hour = 0;
function atFixedTime(fn: (advance: (ms: number) => void) => void) {
  const realNow = Date.now;
  let now = realNow() + ++hour * 3_600_000;
  Date.now = () => now;
  try {
    fn((ms) => now += ms);
  } finally {
    Date.now = realNow;
  }
}

function allowedOutOf(n: number, check: () => { allowed: boolean }): number {
  let allowed = 0;
  for (let i = 0; i < n; i++) if (check().allowed) allowed++;
  return allowed;
}

for (const route of ["/send-checkin-notification", "/escalation-tick", "/send-digest", "/invite-nudge", "/member-left"]) {
  Deno.test(`500 pg_cron calls to ${route} in one minute all pass`, () => {
    atFixedTime(() => {
      assertEquals(allowedOutOf(500, () => checkServiceRoleRateLimit(route)), 500);
    });
  });
}

Deno.test("pg_cron routes still have a finite limit that resets each minute", () => {
  assert(Number.isFinite(PG_CRON_ROUTE_LIMIT));
  atFixedTime((advance) => {
    const check = () => checkServiceRoleRateLimit("/escalation-tick");
    assertEquals(allowedOutOf(PG_CRON_ROUTE_LIMIT + 50, check), PG_CRON_ROUTE_LIMIT);
    advance(20_000);
    assertEquals(check(), { allowed: false, retryAfterSeconds: 40 });
    advance(40_000);
    assertEquals(check(), { allowed: true });
  });
});

Deno.test("a busy check-in minute and other service calls do not starve each other", () => {
  atFixedTime(() => {
    // Exhaust one pg_cron route: the others and ordinary service calls go on.
    allowedOutOf(PG_CRON_ROUTE_LIMIT + 1, () => checkServiceRoleRateLimit("/send-checkin-notification"));
    assertEquals(checkServiceRoleRateLimit("/escalation-tick").allowed, true);
    assertEquals(checkServiceRoleRateLimit("/heartbeat").allowed, true);
  });
  atFixedTime(() => {
    // Exhaust the global service limit: pg_cron goes on.
    const routes = ["/a", "/b", "/c", "/d"];
    for (const r of routes) allowedOutOf(60, () => checkServiceRoleRateLimit(r));
    assertEquals(checkServiceRoleRateLimit("/e").allowed, false);
    assertEquals(checkServiceRoleRateLimit("/escalation-tick").allowed, true);
  });
});

Deno.test("other service role limits are unchanged", () => {
  atFixedTime(() => {
    assertEquals(allowedOutOf(100, () => checkServiceRoleRateLimit("/heartbeat")), 60);
  });
  atFixedTime(() => {
    assertEquals(allowedOutOf(100, () => checkServiceRoleRateLimit("/redeem-code")), 20);
  });
  atFixedTime(() => {
    let allowed = 0;
    for (const r of ["/a", "/b", "/c", "/d", "/e"]) {
      allowed += allowedOutOf(60, () => checkServiceRoleRateLimit(r));
    }
    assertEquals(allowed, 200);
  });
});

Deno.test("user-facing limits are unchanged", () => {
  const expected: Record<string, number> = {
    "/invite-receiver": 5,
    "/on-demand-checkin": 10,
    "/redeem-code": 5,
    "/preview-invite": 5,
    "/admin-blog-ai": 90,
    "/admin-blog": 60,
    "/admin-social": 30,
    "/process-checkin-response": 30,
  };
  // A signed-in user calling a pg_cron route gets the ordinary limit.
  for (const route of PG_CRON_ROUTES) expected[route] = 30;
  atFixedTime(() => {
    for (const [route, limit] of Object.entries(expected)) {
      assertEquals(allowedOutOf(200, () => checkRateLimit("user-1", route)), limit, route);
    }
    assertEquals(checkRateLimit("user-2", "/redeem-code").allowed, true);
  });
});
