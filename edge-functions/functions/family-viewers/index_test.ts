import { assert, assertEquals, assertMatch, assertStringIncludes } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Call, Reply } from "../../shared/fake-db_fixture.ts";
import type { AuthResult } from "../../shared/auth.ts";

// TOP-024. The rules about who and how many are in migration 00066, tested in
// supabase/tests/test_viewer_invites.sql. These are the routes around it.

const OWNER = "11111111-1111-4111-8111-111111111111";
const FAMILY = "22222222-2222-4222-8222-222222222222";
const FRIEND = "33333333-3333-4333-8333-333333333333";
const MOM = "44444444-4444-4444-8444-444444444444";
const INVITE = "55555555-5555-4555-8555-555555555555";
const REQUEST = "66666666-6666-4666-8666-666666666666";
const PHONE = "+15005550110";
const env = { TWILIO_ACCOUNT_SID: "test", TWILIO_AUTH_TOKEN: "test", TWILIO_FROM_NUMBER: "+15005550006" };

type Handler = (req: Request, auth: AuthResult) => Promise<Response>;
const load = {
  viewers: async () => (await import("./index.ts")).handleFamilyViewers,
  link: async () => (await import("../invite-receiver/index.ts")).handleInviteReceiver,
  code: async () => (await import("../redeem-code/index.ts")).handleRedeemCode,
  phone: async () => (await import("../auto-join/index.ts")).handleAutoJoin,
  tick: async () => (await import("../escalation-tick/index.ts")).handleEscalationTick,
};

const ok = (body: unknown): Reply => ({ status: 200, body });

/** Calls one handler and returns its answer, the database calls and the texts sent. */
async function call(
  handler: () => Promise<Handler>,
  body: unknown,
  answers: (call: Call) => Reply,
  userId: string | null = OWNER,
) {
  const texts: string[] = [];
  const saved = { ...console };
  console.error = console.log = console.warn = console.info = () => {};
  try {
    const { result, calls } = await withFakeDb(env, answers, async () => {
      const res = await (await handler())(
        new Request("http://edge.test/", { method: "POST", body: typeof body === "string" ? body : JSON.stringify(body) }),
        userId ? { authenticated: true, isServiceRole: false, userId } : { authenticated: true, isServiceRole: true },
      );
      return { status: res.status, body: await res.json() };
    }, (_url, init) => {
      texts.push(new URLSearchParams(String(init.body)).get("To")!);
      return Response.json({ sid: "x" }, { status: 201 });
    });
    return { ...result, calls, texts };
  } finally {
    Object.assign(console, saved);
  }
}

// ---- The route ----

const invite = (answers: (c: Call) => Reply, extra: Record<string, unknown> = {}) =>
  call(load.viewers, { action: "invite", family_id: FAMILY, name: " Jo ", phone: PHONE, ...extra }, answers);

Deno.test("inviting asks the database as the signed-in user, and returns what the owner sends", async () => {
  const expires_at = "2026-12-29T00:00:00+00:00";
  const r = await invite(
    () => ok({ status: "created", invite_id: INVITE, expires_at, mode: "solo" }),
    // A caller cannot name someone else as the owner.
    { p_owner_id: FRIEND, owner_id: FRIEND },
  );
  const { invite_token: token, pairing_code: code, invite_message: message, ...rest } = r.body;
  assertMatch(token, /^[0-9a-f]{64}$/);
  assertMatch(code, /^\d{6}$/);
  const invite_link = `https://dailyok.net/invite/${token}?code=${code}&for=alerts`;
  assertEquals([r.status, rest], [200, { success: true, invite_id: INVITE, expires_at, invite_link }]);
  for (const part of ["Hi Jo!", invite_link, code, "if I ever miss it"]) assertStringIncludes(message, part);
  assertEquals(message.includes("I'm OK"), false, "a friend is not told to check in");
  assertEquals(r.calls.map((c) => [c.target, c.body]), [["rpc/create_viewer_invite", {
    p_family_id: FAMILY, p_owner_id: OWNER, p_name: "Jo", p_phone: PHONE, p_token: token, p_pairing_code: code,
  }]]);
  const family = await invite(() => ok({ status: "created", invite_id: INVITE, expires_at, mode: "family" }));
  assertStringIncludes(family.body.invite_message, "if one is missed");
});

Deno.test("a full plan has its own error, with the numbers to show", async () => {
  const full = (max_viewers: number) =>
    invite(() => ok({ status: "limit_reached", max_viewers, viewer_count: max_viewers, pending_count: 0 }));
  const one = await full(1);
  assertEquals([one.status, one.body], [403, {
    error: "Your plan allows one person to get alerts, counting invites that are still open. Upgrade, or remove someone first.",
    reason: "limit_reached", max_viewers: 1, viewer_count: 1, pending_count: 0,
  }]);
  assertMatch((await full(0)).body.error, /doesn't include/);
  assertMatch((await full(3)).body.error, /3 people/);
});

Deno.test("listing returns viewers and open invites with the text to send, never the bare token", async () => {
  const viewer = { user_id: FRIEND, name: "Jo", joined_at: "2026-12-01T00:00:00+00:00" };
  const open = { id: INVITE, name: "Al", phone: PHONE, pairing_code: "123456", created_at: "a", expires_at: "b" };
  const r = await call(load.viewers, { action: "list", family_id: FAMILY }, () =>
    ok({ status: "ok", mode: "family", max_viewers: 3, viewers: [viewer], invites: [{ ...open, token: "ab12" }] }));
  const { invite_message, ...listed } = r.body.invites[0];
  assertStringIncludes(invite_message, "Hi Al!");
  assertEquals({ ...r.body, invites: [listed] }, {
    success: true, mode: "family", max_viewers: 3, full: false, viewers: [viewer],
    invites: [{ ...open, invite_link: "https://dailyok.net/invite/ab12?code=123456&for=alerts" }],
  });
  const full = await call(load.viewers, { action: "list", family_id: FAMILY }, () =>
    ok({ status: "ok", mode: "solo", max_viewers: 1, viewers: [viewer], invites: [] }));
  assertEquals(full.body.full, true);
});

Deno.test("revoking and removing pass on who and what, and their outcome", async () => {
  for (const [action, id, fn, param, done] of [
    ["revoke_invite", "invite_id", "rpc/revoke_viewer_invite", "p_invite_id", "revoked"],
    ["remove", "user_id", "rpc/remove_family_viewer", "p_user_id", "removed"],
  ]) {
    const send = (status: string, target: unknown = FRIEND) =>
      call(load.viewers, { action, family_id: FAMILY, [id]: target }, () => ok({ status }));
    const r = await send(done);
    assertEquals([r.status, r.body], [200, { success: true }]);
    assertEquals(r.calls.map((c) => [c.target, c.body]), [[fn, { p_family_id: FAMILY, p_owner_id: OWNER, [param]: FRIEND }]]);
    const gone = await send("not_found");
    assertEquals([gone.status, gone.body.reason], [404, "not_found"]);
    assertEquals((await send(done, "nonsense")).status, 400);
  }
});

Deno.test("someone who does not own the family gets a 403 for every action", async () => {
  for (const body of [
    { action: "list" }, { action: "invite", name: "Jo", phone: PHONE },
    { action: "revoke_invite", invite_id: INVITE }, { action: "remove", user_id: FRIEND },
  ]) {
    const r = await call(load.viewers, { family_id: FAMILY, ...body }, () => ok({ status: "not_owner" }), FRIEND);
    assertEquals([r.status, r.body.reason], [403, "not_owner"]);
  }
});

Deno.test("a bad request never reaches the database", async () => {
  const good = { action: "invite", family_id: FAMILY, name: "Jo", phone: PHONE };
  for (const body of [
    "not json", null, {}, { ...good, action: "other" }, { ...good, family_id: "x" }, { ...good, family_id: 7 },
    { ...good, name: "  " }, { ...good, name: 7 }, { ...good, name: "x".repeat(256) },
    { ...good, phone: "12345" }, { ...good, phone: undefined }, { ...good, phone: "5".repeat(21) },
  ]) {
    const r = await call(load.viewers, body, () => ok({ status: "created" }));
    assertEquals([r.status, r.calls.length], [400, 0], JSON.stringify(body));
  }
  assertEquals((await call(load.viewers, good, () => ok(null), null)).status, 401);
});

Deno.test("before migration 00066 the route says try again later, and a taken code is replaced", async () => {
  const missing = await invite(() => ({ status: 404, body: { code: "PGRST202", message: "not found" } }));
  assertEquals([missing.status, missing.body.reason], [503, "unavailable"]);
  const taken: Reply = { status: 409, body: { code: "23505", message: "duplicate" } };
  let tries = 0;
  const second = await invite(() => ++tries === 1 ? taken : ok({ status: "created", invite_id: INVITE, mode: "solo" }));
  const codes = second.calls.map((c) => (c.body as { p_pairing_code: string }).p_pairing_code);
  assertEquals([second.status, codes.length, second.body.pairing_code], [200, 2, codes[1]]);
  const never = await invite(() => taken);
  assertEquals([never.status, never.calls.length], [503, 3]);
});

// ---- Joining ----

interface Open { id: string; role: string; phone: string }
/** The database as someone who may join sees it. `redeemed` collects invite ids. */
function joining(invites: Open[], redeemed: string[], outcome?: unknown) {
  return ({ method, target, body }: Call): Reply => {
    if (target.startsWith("/auth/v1/admin/users/")) return ok({ id: FRIEND, phone: PHONE.slice(1), phone_confirmed_at: "x" });
    if (target === "invite_tokens" && method === "GET") return ok(invites);
    if (target === "rpc/pairing_code_retry_after") return ok(0);
    if (target === "rpc/redeem_invite") {
      const id = (body as { p_invite_id: string }).p_invite_id;
      redeemed.push(id);
      const { role } = invites.find((i) => i.id === id)!;
      return ok(outcome ?? {
        status: "joined", family_id: FAMILY, member_id: "m", role, name: "Jo", owner_name: "Sam",
        checkin_time: role === "viewer" ? null : "08:00:00",
      });
    }
    return { status: 201, body: null };
  };
}
const one = (answers: (c: Call) => Reply) => (c: Call): Reply => {
  const reply = answers(c);
  return c.target === "invite_tokens" && Array.isArray(reply.body) ? ok(reply.body[0]) : reply;
};
const TOKEN = "ab".repeat(32);
const paths = {
  link: (a: (c: Call) => Reply, extra = {}) => call(load.link, { action: "accept", token: TOKEN, timezone: "Europe/Paris", ...extra }, one(a), FRIEND),
  code: (a: (c: Call) => Reply, extra = {}) => call(load.code, { code: "123456", timezone: "Europe/Paris", ...extra }, one(a), FRIEND),
  phone: (a: (c: Call) => Reply, extra = {}) => call(load.phone, { timezone: "Europe/Paris", ...extra }, a, FRIEND),
};
const viewerInvite: Open = { id: "for-alerts", role: "viewer", phone: PHONE };
const receiverInvite: Open = { id: "to-check-in", role: "receiver", phone: PHONE };

for (const accepts_viewer of [true, "true"]) {
  Deno.test(`the link, the code and the phone number each join a viewer: ${typeof accepts_viewer}`, async () => {
    for (const [path, join] of Object.entries(paths)) {
      const redeemed: string[] = [];
      const r = await join(joining([viewerInvite], redeemed), { accepts_viewer });
      assertEquals([r.status, r.body.role, r.body.checkin_time, r.body.owner_name], [200, "viewer", null, "Sam"], path);
      assertEquals(redeemed, ["for-alerts"], path);
    }
  });
}

Deno.test("an app that would show the check-in screen is told to update, and the invite stays open", async () => {
  const redeemed: string[] = [];
  const answers = joining([viewerInvite], redeemed);
  for (const join of [paths.link, paths.code]) {
    const r = await join(answers);
    // iOS takes a 409 as joined and counts a 400 as a mistyped code.
    assertEquals([r.status, r.body.reason], [403, "update_required"]);
    assertMatch(r.body.error, /Update the app/);
  }
  const phone = await paths.phone(answers);
  assertEquals([phone.status, phone.body.matched, phone.body.reason], [200, false, "update_required"]);
  assertEquals(redeemed, []);
});

Deno.test("an invite to check in is redeemed as before by the apps already installed", async () => {
  const joined = { family_id: FAMILY, role: "receiver", checkin_time: "08:00:00", owner_name: "Sam" };
  for (const [path, expected] of Object.entries({
    link: { success: true, name: "Jo", ...joined }, code: { success: true, name: "Jo", ...joined }, phone: { matched: true, ...joined },
  })) {
    const r = await paths[path as keyof typeof paths](joining([receiverInvite], []));
    assertEquals([r.status, r.body], [200, expected], path);
  }
  // A newer viewer invite to the same number does not hide it from an older app.
  const redeemed: string[] = [];
  assertEquals((await paths.phone(joining([viewerInvite, receiverInvite], redeemed))).body, { matched: true, ...joined });
  assertEquals(redeemed, ["to-check-in"]);
});

Deno.test("the phone number joins someone to check in before it joins them to get alerts", async () => {
  // Apps look for an invite only while the person has no family, so the one left over is
  // not looked for again. Missing the check-ins is the worse of the two.
  const redeemed: string[] = [];
  const r = await paths.phone(joining([viewerInvite, receiverInvite], redeemed), { accepts_viewer: true });
  assertEquals([r.body.role, redeemed], ["receiver", ["to-check-in"]]);
});

Deno.test("a plan that is full says so in words for the kind of invite", async () => {
  const full = { status: "limit_reached", family_id: FAMILY };
  for (const [path, join] of Object.entries(paths)) {
    const viewer = (await join(joining([viewerInvite], [], full), { accepts_viewer: true })).body;
    const receiver = (await join(joining([receiverInvite], [], full))).body;
    assertEquals([viewer.reason, receiver.reason], ["limit_reached", "limit_reached"], path);
    assertMatch(viewer.error ?? viewer.message, /getting alerts/);
    assertMatch(receiver.error ?? receiver.message, /no free receiver slots/);
  }
});

Deno.test("invite-receiver answers and stores exactly what it did", async () => {
  const r = await call(load.link, { family_id: FAMILY, name: "Mom", phone: PHONE, checkin_time: "09:00" }, (c) => {
    if (c.target === "families") return ok({ owner_id: OWNER, max_receivers: 1, mode: "family" });
    if (c.method === "HEAD") return { status: 200, body: null, headers: { "content-range": "*/0" } };
    return c.method === "GET" ? ok([]) : { status: 201, body: null };
  });
  const { invite_token: token, pairing_code: code, invite_message, ...rest } = r.body;
  assertEquals([r.status, rest], [200, {
    success: true, sms_sent: false, invite_link: `https://dailyok.net/invite/${token}?code=${code}`,
  }]);
  assertStringIncludes(invite_message, `you just tap "I'm OK" once a day`);
  assertEquals(r.calls.find((c) => c.target === "invite_tokens" && c.method === "POST")!.body, {
    family_id: FAMILY, role: "receiver", phone: PHONE, name: "Mom", checkin_time: "09:00", token, pairing_code: code,
  });
});

// ---- From the invite to the alert ----

for (const mode of ["family", "solo"] as const) {
  const step = mode === "solo" ? 2 : 3;
  Deno.test(`a viewer who accepts is alerted at step ${step}: ${mode}`, async () => {
    // The part of the database these routes share. The SQL test runs the real functions.
    let open: Open | null = null;
    const members = [{ user_id: OWNER, role: "owner" }];
    const world = (c: Call): Reply => {
      const args = c.body as Record<string, string>;
      const user = (c.query.get("id") ?? "").replace("eq.", "");
      if (c.target === "rpc/create_viewer_invite") {
        open = { id: INVITE, role: "viewer", phone: args.p_phone };
        return ok({ status: "created", invite_id: INVITE, mode });
      }
      if (c.target === "rpc/redeem_invite") {
        members.push({ user_id: args.p_user_id, role: open!.role });
        return ok({ status: "joined", family_id: FAMILY, role: open!.role, checkin_time: null });
      }
      if (c.target === "invite_tokens") return ok(open);
      if (c.target === "families") return ok({ owner_id: OWNER, mode });
      if (c.target === "family_members") {
        const role = c.query.get("role")?.replace("eq.", "");
        if (!role) return ok({ id: "member" });
        assertEquals(c.query.get("status"), "eq.active");
        return ok(members.filter((m) => m.role === role).map(({ user_id }) => ({ user_id })));
      }
      if (c.target === "checkin_requests" && c.method === "GET") return ok({ status: "pending" });
      if (c.target === "receiver_settings") return ok({ sms_escalation_enabled: true });
      if (c.target === "users") return ok({ display_name: "Sam", phone: user === FRIEND ? PHONE : "+15005550199" });
      return c.method === "GET" ? ok([]) : { status: 201, body: null };
    };
    const missed = {
      request_id: REQUEST, family_id: FAMILY, owner_id: OWNER, receiver_id: mode === "solo" ? OWNER : MOM, escalation_step: step,
    };
    assertEquals((await call(load.tick, missed, world, null)).texts, [], "nobody to alert before");

    const sent = await call(load.viewers, { action: "invite", family_id: FAMILY, name: "Jo", phone: PHONE }, world);
    assertEquals((await call(load.tick, missed, world, null)).texts, [], "nor while the invite is open");
    const joined = await call(load.link, { action: "accept", token: sent.body.invite_token, accepts_viewer: true }, world, FRIEND);
    assertEquals(joined.body.role, "viewer");

    const alert = await call(load.tick, missed, world, null);
    assertEquals([alert.status, alert.texts], [200, [PHONE]]);
    assert(alert.calls.some((c) =>
      c.target === "notification_log" && c.method === "POST" &&
      (c.body as Record<string, string>).user_id === FRIEND && (c.body as Record<string, string>).type === "viewer_alert"
    ));
  });
}
