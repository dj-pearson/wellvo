import { assertEquals, assertMatch } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Call, Reply } from "../../shared/fake-db_fixture.ts";
import type { AuthResult } from "../../shared/auth.ts";

// TOP-027. Someone who already has a home opens an invite.

const OWNER = "11111111-1111-4111-8111-111111111111";
const FAMILY = "22222222-2222-4222-8222-222222222222";
const ME = "33333333-3333-4333-8333-333333333333";
const OTHER = "77777777-7777-4777-8777-777777777777";
const PHONE = "15005550110";
const TOKEN = "ab".repeat(32);

type Handler = (req: Request, auth: AuthResult) => Promise<Response>;
const load = {
  preview: async () => (await import("./index.ts")).handlePreviewInvite,
  link: async () => (await import("../invite-receiver/index.ts")).handleInviteReceiver,
  code: async () => (await import("../redeem-code/index.ts")).handleRedeemCode,
  phone: async () => (await import("../auto-join/index.ts")).handleAutoJoin,
};
const ok = (body: unknown): Reply => ({ status: 200, body });
const broken: Reply = { status: 400, body: { code: "XX000", message: "broken" } };

interface World {
  role?: string;
  used?: boolean;
  expired?: boolean;
  noInvite?: boolean;
  /** My memberships and families. */
  members?: { family: string; role: string }[];
  owned?: { family: string; mode: string }[];
  /** Answers instead of the world when it returns something. */
  override?: (c: Call) => Reply | undefined;
}

/** Answers with rows that fit the filters each query sends. */
function database(w: World) {
  const id = (c: Call, column: string) => c.query.get(column);
  const allows = (filter: string | null, value: string) =>
    !filter || (filter.startsWith("neq.") ? filter !== `neq.${value}` : filter === `eq.${value}`);
  return (c: Call): Reply => {
    const other = w.override?.(c);
    if (other) return other;
    const role = w.role ?? "viewer";
    if (c.target.startsWith("/auth/v1/admin/users/")) return ok({ id: ME, phone: PHONE, phone_confirmed_at: "x" });
    if (c.target === "rpc/pairing_code_retry_after") return ok(0);
    if (c.target === "rpc/redeem_invite") {
      return ok({ status: "joined", family_id: FAMILY, member_id: "m", role, name: "Jo", owner_name: "Sam", checkin_time: null });
    }
    if (c.target === "invite_tokens" && c.method === "GET") {
      const row = {
        id: "invite", role, family_id: FAMILY, checkin_time: "08:00:00", phone: PHONE,
        used_by: w.used ? OTHER : null, expires_at: w.expired ? "2020-01-01T00:00:00Z" : "2099-01-01T00:00:00Z",
      };
      const openOnly = c.query.has("used_by");
      const rows = w.noInvite || (openOnly && (w.used || w.expired)) ? [] : [row];
      return ok(id(c, "phone") || c.query.has("order") ? rows : rows[0] ?? null);
    }
    if (c.target === "family_members" && c.method === "GET") {
      return ok((w.members ?? []).filter((m) => allows(id(c, "family_id"), m.family) && allows(id(c, "role"), m.role))
        .map((m) => ({ id: "m", family_id: m.family })));
    }
    if (c.target === "families") {
      if (!c.query.has("owner_id")) return ok({ owner_id: OWNER });
      return ok((w.owned ?? []).filter((f) => allows(id(c, "id"), f.family) && allows(id(c, "mode"), f.mode))
        .map((f) => ({ id: f.family })));
    }
    if (c.target === "users") return ok({ display_name: "Sam" });
    return { status: 201, body: null };
  };
}

async function call(handler: () => Promise<Handler>, body: unknown, world: World, userId: string | null = ME) {
  const saved = { ...console };
  console.error = console.log = console.warn = console.info = () => {};
  try {
    const { result, calls } = await withFakeDb({}, database(world), async () => {
      const res = await (await handler())(
        new Request("http://edge.test/", { method: "POST", body: typeof body === "string" ? body : JSON.stringify(body) }),
        userId ? { authenticated: true, isServiceRole: false, userId } : { authenticated: true, isServiceRole: true },
      );
      return { status: res.status, body: await res.json() };
    });
    return { ...result, calls, redeemed: calls.some((c) => c.target === "rpc/redeem_invite") };
  } finally {
    Object.assign(console, saved);
  }
}

const byLink = (world: World, extra = {}) => call(load.preview, { token: TOKEN, accepts_viewer: "true", ...extra }, world);
const byCode = (world: World, extra = {}) => call(load.preview, { code: "123456", accepts_viewer: "true", ...extra }, world);
const SOLO = { owned: [{ family: OTHER, mode: "solo" }] };
const RECEIVER = { members: [{ family: OTHER, role: "receiver" }] };

Deno.test("a preview says who invited them and for what, and joins nothing", async () => {
  for (const [name, home] of Object.entries({ solo: SOLO, receiver: RECEIVER, viewer: { members: [{ family: OTHER, role: "viewer" }] } })) {
    for (const preview of [byLink, byCode]) {
      const r = await preview({ ...home });
      assertEquals([r.status, r.body], [200, { role: "viewer", owner_name: "Sam", checkin_time: null }], name);
      const writes = r.calls.filter((c) => c.method !== "GET" && c.target !== "rpc/pairing_code_retry_after");
      assertEquals(writes.map((c) => c.target).filter((t) => t !== "pairing_code_attempts"), [], name);
    }
  }
  const checkIn = await byLink({ role: "receiver", members: [{ family: OTHER, role: "viewer" }] });
  assertEquals(checkIn.body, { role: "receiver", owner_name: "Sam", checkin_time: "08:00:00" });
});

Deno.test("an invite to check in is refused by every way in, and stays open", async () => {
  for (const [home, words] of [[RECEIVER, /another family/], [SOLO, /for yourself/]] as const) {
    const world: World = { role: "receiver", ...home };
    for (const preview of [byLink, byCode]) {
      const r = await preview(world);
      assertEquals([r.status, r.body.refusal.reason, r.redeemed], [200, "already_checks_in", false]);
      assertMatch(r.body.refusal.error, words);
    }
    // 403: apps already installed show its text, and take 409 as joined.
    const link = await call(load.link, { action: "accept", token: TOKEN }, world);
    const code = await call(load.code, { code: "123456" }, world);
    for (const r of [link, code]) {
      assertEquals([r.status, r.body.reason, r.redeemed], [403, "already_checks_in", false]);
      assertMatch(r.body.error, words);
    }
    const phone = await call(load.phone, {}, world);
    assertEquals([phone.status, phone.body.matched, phone.body.reason, phone.redeemed], [200, false, "already_checks_in", false]);
    assertMatch(phone.body.message, words);
  }
});

Deno.test("nobody else is refused, and a viewer invite never is", async () => {
  const joins: World[] = [
    { role: "receiver" },
    { role: "receiver", members: [{ family: OTHER, role: "viewer" }] },
    // Their own family again: redeem_invite answers "already a member".
    { role: "receiver", members: [{ family: FAMILY, role: "receiver" }] },
    { role: "viewer", ...RECEIVER },
    { role: "viewer", ...SOLO },
  ];
  for (const world of joins) {
    const accepts_viewer = true;
    const answers = [
      await call(load.link, { action: "accept", token: TOKEN, accepts_viewer }, world),
      await call(load.code, { code: "123456", accepts_viewer }, world),
      await call(load.phone, { accepts_viewer }, world),
    ];
    for (const r of answers) assertEquals([r.status, r.redeemed], [200, true], JSON.stringify(world));
  }
});

Deno.test("when the database can't say whether they check in elsewhere, nobody joins and the app can retry", async () => {
  const world: World = {
    role: "receiver",
    override: (c) => c.target === "family_members" && c.query.get("role") === "eq.receiver" ? broken : undefined,
  };
  for (const r of [
    await byLink(world), await call(load.link, { action: "accept", token: TOKEN }, world),
    await call(load.code, { code: "123456" }, world), await call(load.phone, {}, world),
  ]) assertEquals([r.status, r.body.reason, r.redeemed], [503, "unavailable", false]);
});

Deno.test("before migration 00065 a missing mode column doesn't stop anyone joining", async () => {
  const world: World = {
    role: "receiver",
    override: (c) => c.target === "families" && c.query.has("mode") ? { status: 400, body: { code: "42703", message: "no column" } } : undefined,
  };
  const r = await call(load.link, { action: "accept", token: TOKEN }, world);
  assertEquals([r.status, r.redeemed], [200, true]);
});

Deno.test("someone who runs a family is told why they can't check in with another", async () => {
  const world: World = { role: "receiver", owned: [{ family: OTHER, mode: "family" }] };
  assertEquals((await byLink(world)).body.refusal.reason, "owns_family");
  assertEquals((await byLink({ ...world, role: "viewer" })).body.refusal, undefined);
});

Deno.test("a used or expired link is recognised only by people in that family", async () => {
  for (const old of [{ used: true }, { expired: true }]) {
    for (const mine of [{ members: [{ family: FAMILY, role: "receiver" }] }, { owned: [{ family: FAMILY, mode: "family" }] }]) {
      const r = await byLink({ role: "receiver", ...old, ...mine });
      assertEquals([r.status, r.body.refusal.reason], [200, "already_member"]);
    }
    const stranger = await byLink({ role: "receiver", ...old, ...RECEIVER });
    assertEquals([stranger.status, stranger.body], [400, { error: "This invite link is invalid or has expired" }]);
  }
});

Deno.test("a wrong code counts towards the same limit as redeeming one", async () => {
  const r = await byCode({ noInvite: true });
  assertEquals([r.status, r.body.attemptsRemaining], [400, 9]);
  assertEquals(r.calls.find((c) => c.target === "pairing_code_attempts" && c.method === "POST")!.body, {
    user_id: ME, ip: null, succeeded: false,
  });
  const locked = await byCode({ override: (c) => c.target === "rpc/pairing_code_retry_after" ? ok(60) : undefined });
  assertEquals([locked.status, locked.body.locked, locked.body.retryAfterSeconds], [429, true, 60]);
  assertEquals(locked.calls.some((c) => c.target === "invite_tokens"), false);
});

Deno.test("an app too old for viewer invites is told to update", async () => {
  assertEquals((await byLink({}, { accepts_viewer: undefined })).body.refusal.reason, "update_required");
});

Deno.test("a bad request looks nothing up", async () => {
  for (const body of ["not json", {}, { token: 7 }, { token: "zz" }, { token: "a".repeat(501) }]) {
    const r = await call(load.preview, body, {});
    assertEquals([r.status, r.calls.length], [400, 0], JSON.stringify(body));
  }
  assertEquals((await call(load.preview, { token: TOKEN }, {}, null)).status, 401);
});
