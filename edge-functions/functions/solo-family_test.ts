import { assert, assertEquals, assertMatch } from "std/assert/mod.ts";
import { withFakeDb } from "../shared/fake-db_fixture.ts";
import type { Call, Reply } from "../shared/fake-db_fixture.ts";
import type { AuthResult } from "../shared/auth.ts";

// TOP-016. The owner checks in for themselves in a solo family, and only there.

/** A key made up for this run. */
const key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", key.privateKey));
const env = {
  TWILIO_ACCOUNT_SID: "test",
  TWILIO_AUTH_TOKEN: "test",
  TWILIO_FROM_NUMBER: "+15005550006",
  APNS_KEY_ID: "KEY",
  APNS_TEAM_ID: "TEAM",
  APNS_PRIVATE_KEY: btoa(
    `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...der))}\n-----END PRIVATE KEY-----`,
  ),
};
const OWNER = "11111111-1111-4111-8111-111111111111";
const FAMILY = "22222222-2222-4222-8222-222222222222";
const RECEIVER = "33333333-3333-4333-8333-333333333333";
const REQUEST = "44444444-4444-4444-8444-444444444444";

interface World {
  /** "missing": migration 00065 has not run. "down": the family row cannot be read. */
  mode: "solo" | "family" | "missing" | "down";
  /** Whose check-in it is, and their role. */
  person?: string;
  role?: string;
  viewers?: string[];
  /** Devices, by user. A token named "broken..." fails. */
  devices?: Record<string, string[]>;
  phones?: Record<string, string>;
  sms?: boolean;
  alertsOn?: boolean;
  /** notification_log rows from earlier steps. */
  prior?: unknown[];
}

const ok = (body: unknown): Reply => ({ status: 200, body });

function database(w: World) {
  let reported = false;
  return ({ method, target, query }: Call): Reply => {
    const user = (query.get("user_id") ?? query.get("id") ?? "").replace("eq.", "");
    if (target === "families") {
      if (w.mode === "down") return { status: 503, body: { message: "starting up" } };
      if (w.mode === "missing" && query.get("select")?.includes("mode")) {
        return { status: 400, body: { code: "42703", message: "column families.mode does not exist" } };
      }
      return ok({ owner_id: OWNER, max_receivers: 1, mode: w.mode });
    }
    if (target === "family_members") {
      const viewers = w.viewers ?? [];
      if (method === "HEAD") {
        const count = query.get("role") === "eq.viewer" ? viewers.length : 0;
        return { status: 200, body: null, headers: { "content-range": `*/${count}` } };
      }
      if (query.get("role") === "eq.viewer") return ok(viewers.map((user_id) => ({ user_id })));
      return ok({ id: "member", role: w.role ?? "owner", status: "active" });
    }
    if (target === "push_tokens") {
      return method === "GET"
        ? ok((w.devices?.[user] ?? []).map((token) => ({ token, platform: "ios" })))
        : { status: 204, body: null };
    }
    if (target === "users") return ok({ display_name: "Sam", timezone: "UTC", phone: w.phones?.[user] ?? null });
    if (target === "receiver_settings") {
      return ok({ sms_escalation_enabled: w.sms ?? false, escalation_enabled: w.alertsOn ?? true, receiver_mode: "standard" });
    }
    if (target === "checkins" && method === "GET") return ok(query.has("id") ? null : []);
    if (target === "checkins") return { status: 201, body: { id: "checkin", checked_in_at: new Date().toISOString() } };
    if (target === "alerts" && method === "POST") return { status: 201, body: { id: "alert" } };
    if (target === "checkin_requests" && method === "GET") {
      return ok({
        id: REQUEST, status: "pending", slot_key: null, requested_by: OWNER,
        receiver_id: w.person ?? OWNER, family_id: FAMILY,
      });
    }
    if (target === "notification_log" && method === "GET") return ok(w.prior ?? []);
    if (target === "unreached_requests") {
      if (reported) return { status: 409, body: { code: "23505", message: "duplicate" } };
      reported = true;
    }
    return method === "GET" ? ok([]) : { status: 201, body: null };
  };
}

type Handler = (req: Request, auth: AuthResult) => Promise<Response>;
interface Push { device: string; title: string; body: string; category?: string; recipient?: string }

/** Calls one handler, `times` over, and returns what it answered, sent and wrote. */
async function call(world: World, body: Record<string, unknown>, load: () => Promise<Handler>, auth?: AuthResult, times = 1) {
  const pushes: Push[] = [];
  const texts: string[] = [];
  const saved = { ...console };
  console.error = console.log = console.warn = console.info = () => {};
  try {
    const { result, calls } = await withFakeDb(env, database(world), async () => {
      const handler = await load();
      let res: Response;
      for (let i = 0; i < times; i++) {
        res = await handler(
          new Request("http://edge.test/", { method: "POST", body: JSON.stringify(body) }),
          auth ?? { authenticated: true, isServiceRole: true },
        );
      }
      return { status: res!.status, body: await res!.json() };
    }, (url, init) => {
      if (url.host === "api.twilio.com") {
        const form = new URLSearchParams(String(init.body));
        texts.push(`${form.get("To")}: ${form.get("Body")}`);
        return Response.json({ sid: "x" }, { status: 201 });
      }
      const device = url.pathname.split("/").pop()!;
      if (device.startsWith("broken")) return Response.json({ reason: "InternalServerError" }, { status: 500 });
      const { aps, recipient_role } = JSON.parse(String(init.body));
      pushes.push({ device, ...aps.alert, category: aps.category, ...(recipient_role && { recipient: recipient_role }) });
      return new Response(null);
    });
    return { ...result, calls, pushes, texts, devices: pushes.map((p) => p.device).sort() };
  } finally {
    Object.assign(console, saved);
  }
}

const written = (calls: Call[], target: string) => calls.filter((c) => c.target === target && c.method !== "GET");

const loadCheckin = async () =>
  (await import("./process-checkin-response/index.ts")).handleProcessCheckinResponse;
const checkIn = (world: World, extra: Record<string, unknown> = {}) => {
  const person = world.person ?? OWNER;
  return call(world, { receiver_id: person, family_id: FAMILY, source: "app", ...extra }, loadCheckin, {
    authenticated: true, isServiceRole: false, userId: person,
  });
};

const loadTick = async () => (await import("./escalation-tick/index.ts")).handleEscalationTick;
const tick = (world: World, step: number, times = 1) =>
  call(world, {
    request_id: REQUEST, receiver_id: world.person ?? OWNER, family_id: FAMILY, owner_id: OWNER, escalation_step: step,
  }, loadTick, undefined, times);

// ---- Checking in ----

Deno.test("a solo owner's own check-in is recorded and closes the request, with no push to themselves", async () => {
  const r = await checkIn({ mode: "solo", devices: { [OWNER]: ["own-phone"] } });
  assertEquals([r.status, r.body.success], [200, true]);
  assertEquals((written(r.calls, "checkins")[0].body as { receiver_id: string }).receiver_id, OWNER);
  assertEquals((written(r.calls, "checkin_requests")[0].body as { status: string }).status, "checked_in");
  assertEquals(r.pushes, []);
});

Deno.test("answering from the notification, which sends only the request id, works for a solo owner", async () => {
  const r = await call({ mode: "solo" }, { checkin_request_id: REQUEST, source: "notification" }, loadCheckin, {
    authenticated: true, isServiceRole: false, userId: OWNER,
  });
  assertEquals(r.status, 200);
  assertEquals(written(r.calls, "checkins").length, 1);
});

for (const mode of ["family", "missing"] as const) {
  Deno.test(`an owner cannot check in for themselves: ${mode}`, async () => {
    for (const response_type of ["ok", "need_help", "call_me"]) {
      const r = await checkIn({ mode, viewers: ["friend"], devices: { friend: ["friend-phone"] } }, { response_type });
      assertEquals([r.status, r.body.error], [403, "Invalid receiver or family"]);
      assertEquals(r.pushes, []);
      assertEquals(r.calls.filter((c) => c.method !== "GET"), [], "nothing written");
    }
  });
}

Deno.test("a viewer cannot check in to a solo family, nor can the solo owner for someone else", async () => {
  assertEquals((await checkIn({ mode: "solo", person: RECEIVER, role: "viewer" })).status, 403);
  // An owner-role row that is not the family's owner, as a half-finished transfer leaves.
  assertEquals((await checkIn({ mode: "solo", person: RECEIVER, role: "owner" })).status, 403);
  const other = await call({ mode: "solo" }, { receiver_id: RECEIVER, family_id: FAMILY }, loadCheckin, {
    authenticated: true, isServiceRole: false, userId: OWNER,
  });
  assertEquals(other.status, 403);
});

Deno.test("an unreadable family is a 503, which the apps retry, not a 403, which drops the check-in", async () => {
  const r = await checkIn({ mode: "down" });
  assertEquals(r.status, 503);
  assertEquals(written(r.calls, "checkins"), []);
});

Deno.test("family mode is unchanged: the receiver checks in, the owner hears, the mode is never asked", async () => {
  for (const mode of ["family", "missing"] as const) {
    const r = await checkIn({ mode, person: RECEIVER, role: "receiver", devices: { [OWNER]: ["owner-phone"] } });
    assertEquals(r.status, 200);
    assertEquals(r.devices, ["owner-phone"]);
    assertEquals(r.calls.some((c) => c.query.get("select")?.includes("mode")), false);
  }
});

Deno.test("a solo owner's call for help goes to every friend, in words meant for friends", async () => {
  const r = await checkIn({
    mode: "solo", viewers: ["friend-1", "friend-2"], sms: true, phones: { "friend-2": "+15005550012" },
    devices: { [OWNER]: ["own-phone"], "friend-1": ["friend-phone"] },
  }, { response_type: "need_help" });
  assertEquals([r.status, r.body.alerted], [200, true]);
  assertEquals(r.devices, ["friend-phone"]);
  assertMatch(r.pushes[0].body, /Sam checked in but indicated they need help\. You're one of the friends/);
  assertEquals(r.texts.length, 1);
  assertMatch(r.texts[0], /^\+15005550012: .*friends/);
});

Deno.test("a call for help says who got it as a viewer, so their app can tell it from one about their own family", async () => {
  const r = await checkIn({
    mode: "family", person: "44444444-4444-4444-8444-444444444444", role: "receiver", viewers: ["friend"],
    devices: { [OWNER]: ["owner-phone"], friend: ["friend-phone"] },
  }, { response_type: "need_help" });
  assertEquals(Object.fromEntries(r.pushes.map((p) => [p.device, p.recipient])), {
    "owner-phone": "owner", "friend-phone": "viewer",
  });
});

Deno.test("a call for help with nobody to alert is never answered as sent, and leaves the request open", async () => {
  const none = await checkIn({ mode: "solo" }, { response_type: "need_help" });
  assertEquals(none.status, 503);
  assertEquals(none.body, { error: "None of your friends could be alerted", alerted: false });
  assertEquals(written(none.calls, "checkins").length, 1, "recorded all the same");
  assertEquals(written(none.calls, "checkin_requests"), []);
  // A friend who never had a phone is nobody either.
  assertEquals((await checkIn({ mode: "solo", viewers: ["friend"] }, { response_type: "call_me" })).status, 503);
});

// ---- Escalation ----

Deno.test("solo step 2 skips the owner and alerts the friends", async () => {
  const r = await tick({
    mode: "solo", viewers: ["friend-1", "friend-2"],
    devices: { [OWNER]: ["own-phone"], "friend-1": ["phone-1"], "friend-2": ["phone-2"] },
  }, 2);
  assertEquals(r.status, 200);
  assertEquals(r.devices, ["phone-1", "phone-2"]);
  assertEquals([r.pushes[0].title, r.pushes[0].category], ["Sam missed a check-in", "URGENT_ALERT"]);
  assertEquals(written(r.calls, "notification_log").map((c) => {
    const { user_id, type, status } = c.body as Record<string, string>;
    return [user_id, type, status];
  }), [["friend-1", "viewer_alert", "sent"], ["friend-2", "viewer_alert", "sent"]]);
  assertEquals(written(r.calls, "checkin_requests"), [], "the clock is left alone");
  assertEquals(written(r.calls, "unreached_requests"), []);
});

Deno.test("family step 2 still goes to the owner, in the same words, whatever the mode column says", async () => {
  for (const mode of ["family", "missing"] as const) {
    const r = await tick({
      mode, person: RECEIVER, viewers: ["friend"], devices: { [OWNER]: ["owner-phone"], friend: ["phone"] },
    }, 2);
    assertEquals(r.pushes, [{
      device: "owner-phone", title: "Missed Check-In", category: "URGENT_ALERT",
      body: "Sam hasn't checked in yet. They've been reminded twice.",
    }]);
    assertEquals(r.calls.some((c) => c.target === "families"), false, "no extra query");
  }
  const step3 = await tick({ mode: "family", person: RECEIVER, viewers: ["friend"], devices: { friend: ["phone"] } }, 3);
  assertEquals([step3.pushes[0].title, step3.pushes[0].body], ["Family Alert", "Sam has missed their check-in today."]);
});

Deno.test("solo step 3 tries only the friend step 2 did not reach", async () => {
  const r = await tick({
    mode: "solo", viewers: ["friend-1", "friend-2"], devices: { "friend-1": ["phone-1"], "friend-2": ["phone-2"] },
    prior: [
      { id: "row-1", user_id: "friend-1", type: "viewer_alert", status: "sent" },
      { id: "row-2", user_id: "friend-2", type: "viewer_alert", status: "failed" },
    ],
  }, 3);
  assertEquals(r.devices, ["phone-2"]);
});

Deno.test("with no friends the user is told so, once per request", async () => {
  const r = await tick({ mode: "solo", devices: { [OWNER]: ["own-phone"] } }, 2, 2);
  assertEquals(r.status, 200);
  assertEquals(r.pushes.length, 1);
  assertEquals([r.pushes[0].device, r.pushes[0].title], ["own-phone", "Nobody was alerted"]);
  assertMatch(r.pushes[0].body, /there is nobody to alert/);
  assertEquals(written(r.calls, "notification_log"), [], "nothing is logged as an alert");
});

Deno.test("friends who could not be reached are retried before the user hears about it", async () => {
  const world: World = { mode: "solo", viewers: ["friend"], devices: { [OWNER]: ["own-phone"], friend: ["broken-phone"] } };
  const step2 = await tick(world, 2);
  assertEquals([step2.status, step2.pushes], [503, []]);
  assertEquals(written(step2.calls, "unreached_requests"), []);
  const step3 = await tick(world, 3);
  assertEquals(step3.devices, ["own-phone"]);
  assertMatch(step3.pushes[0].body, /couldn't reach any of your friends/);
});

Deno.test("an owner alert that went to the solo user themselves does not count as someone knowing", async () => {
  const r = await tick({
    mode: "solo", devices: { [OWNER]: ["own-phone"] },
    prior: [{ id: "row-1", user_id: OWNER, type: "owner_alert", status: "sent" }],
  }, 3);
  assertEquals(r.pushes.map((p) => [p.device, p.title]), [["own-phone", "Nobody was alerted"]]);
});

Deno.test("an unreadable family still alerts the friends, not the person who missed it", async () => {
  const r = await tick({ mode: "down", viewers: ["friend"], devices: { [OWNER]: ["own-phone"], friend: ["phone"] } }, 2);
  assertEquals([r.status, r.devices], [200, ["phone"]]);
});

// ---- The daily prompt ----

const prompt = async (world: World) =>
  (await call(world, { receiver_id: world.person ?? OWNER, family_id: FAMILY, type: "scheduled" },
    async () => (await import("./send-checkin-notification/index.ts")).handleSendCheckinNotification)).pushes[0].body;

Deno.test("the solo prompt says who would be alerted; the family prompt is unchanged", async () => {
  const devices = { [OWNER]: ["own-phone"], [RECEIVER]: ["phone"] };
  assertMatch(await prompt({ mode: "solo", devices, viewers: ["friend"] }), /we'll alert your friends/);
  assertMatch(await prompt({ mode: "solo", devices }), /Nobody will be alerted/);
  assertMatch(await prompt({ mode: "solo", devices, viewers: ["friend"], alertsOn: false }), /you turned alerts off/);
  const family = "Tap to let your family know you're OK.";
  assertEquals(await prompt({ mode: "family", devices, person: RECEIVER }), family);
  for (const mode of ["family", "missing", "down"] as const) assertEquals(await prompt({ mode, devices }), family);
});

// ---- Around it ----

Deno.test("Undo works for a solo owner's own check-in", async () => {
  const world = database({ mode: "solo" });
  const { result, calls } = await withFakeDb(env, (c) =>
    c.target === "checkins" && c.method === "GET"
      ? ok({ id: "checkin", checked_in_at: new Date().toISOString() })
      : world(c), async () => {
    const { handleUndoCheckin } = await import("./undo-checkin/index.ts");
    const res = await handleUndoCheckin(
      new Request("http://edge.test/", { method: "POST", body: JSON.stringify({ family_id: FAMILY }) }),
      { authenticated: true, isServiceRole: false, userId: OWNER },
    );
    return { status: res.status, body: await res.json() };
  });
  assertEquals(result, { status: 200, body: { success: true, undone_checkin_id: "checkin" } });
  assertEquals((written(calls, "checkin_requests")[0].body as { status: string }).status, "pending");
});

Deno.test("a solo owner is told at once that a receiver cannot be invited; other owners invite as before", async () => {
  const invite = (mode: World["mode"]) =>
    call({ mode }, { family_id: FAMILY, name: "Mom", phone: "+15005550011" },
      async () => (await import("./invite-receiver/index.ts")).handleInviteReceiver,
      { authenticated: true, isServiceRole: false, userId: OWNER });
  const solo = await invite("solo");
  assertEquals(solo.status, 403);
  assertMatch(solo.body.error, /your own check-ins/);
  assertEquals(written(solo.calls, "invite_tokens"), []);
  for (const mode of ["family", "missing"] as const) assertEquals((await invite(mode)).status, 200);
});

Deno.test("the digest says nothing about a solo family, rather than that nothing was missed", async () => {
  const base = database({ mode: "solo", devices: { [OWNER]: ["own-phone"] } });
  const { result } = await withFakeDb(env, (c) => {
    if (c.target === "users") return ok({ display_name: "Sam", digest_frequency: "daily" });
    if (c.target === "families") return ok({ id: FAMILY, name: "Sam" });
    if (c.target === "family_members") return ok([]);
    return base(c);
  }, async () => {
    const { handleSendDigest } = await import("./send-digest/index.ts");
    const res = await handleSendDigest(
      new Request("http://edge.test/", { method: "POST", body: JSON.stringify({ owner_id: OWNER }) }),
      { authenticated: true, isServiceRole: true },
    );
    return await res.json();
  });
  assert(result.sent === 0 && result.skipped === "no active receivers", JSON.stringify(result));
});
