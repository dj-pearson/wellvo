import { assert, assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Call, Reply } from "../../shared/fake-db_fixture.ts";
import { quietly } from "../../shared/email_fixture.ts";
import { signTwilioRequest } from "../../shared/twilio-signature.ts";

// TOP-015. The database functions are tested for real in test_00064_text_checkins.sql;
// here they keep just enough state to answer the next text.

/** A key made up for this run. */
const key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", key.privateKey));
const URL_ = "https://functions.example.test/twilio-inbound";
const env = {
  TEXT_CHECKINS_ENABLED: "true",
  TWILIO_INBOUND_URL: URL_,
  TWILIO_ACCOUNT_SID: "test",
  TWILIO_AUTH_TOKEN: "made-up",
  TWILIO_FROM_NUMBER: "+15005550006",
  APNS_KEY_ID: "KEY",
  APNS_TEAM_ID: "TEAM",
  APNS_PRIVATE_KEY: btoa(`-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...der))}\n-----END PRIVATE KEY-----`),
};
const MOM = "11111111-1111-4111-8111-111111111111";
const FAMILY_A = "aaaaaaaa-2222-4222-8222-222222222222";
const FAMILY_B = "bbbbbbbb-2222-4222-8222-222222222222";
const PHONE = "+15005550010";
const minutesAgo = (m: number) => new Date(Date.now() - m * 60_000).toISOString();

interface TestFamily {
  id: string;
  owner: string;
  status: "pending" | "active" | "stopped" | "declined" | "ended";
  askedAt: string;
  open: { id: string; slot_key: string | null; created_at: string; type?: string }[];
  told: boolean;
  /** The owner had turned the check-ins off. */
  paused?: boolean;
}
const family = (id: string, owner: string, over: Partial<TestFamily> = {}): TestFamily => ({
  id, owner, status: "active", askedAt: minutesAgo(5000), open: [], told: true, ...over,
});
const prompt = (minutes: number, slot_key: string | null = null) => ({
  id: `request-${minutes}`, slot_key, type: "scheduled", created_at: minutesAgo(minutes),
});

type Row = Record<string, unknown>;

function world(families: TestFamily[]) {
  const w = {
    families,
    optedOut: false,
    account: families.some((f) => f.status !== "pending") ? MOM : null as string | null,
    accounts: [] as Row[],
    inbound: new Map<string, { status: string; received_at: string; kind: string }>(),
    checkins: [] as Row[],
    alerts: [] as Row[],
    /** Owners whose phone cannot be reached. */
    unreachable: new Set<string>(),
    /** Answers instead, when it returns something. */
    fail: (_: Call): Reply | undefined => undefined,
    accept: "joined",
    pushes: [] as { to: string; title: string; type: string }[],
    texts: [] as { to: string; body: string }[],
  };
  const byId = (id: string | null) => w.families.find((f) => `eq.${f.id}` === id);
  const notices = (status: string) =>
    w.families.filter((f) => f.status === status && !f.told).map((f) => ({
      consent_id: f.id, family_id: f.id, user_id: MOM, name: "Mom", owner_id: f.owner, owner_name: f.owner, sms_enabled: false,
      stopped_at: minutesAgo(1), checkins_on: !f.paused,
    }));
  const ok = (body: unknown): Reply => ({ status: 200, body });

  function rpc(name: string, args: Row): Reply {
    switch (name) {
      case "text_context":
        return ok({
          opted_out: w.optedOut,
          recent_unclear: [...w.inbound.values()].filter((i) => ["unclear", "no"].includes(i.kind)).length,
          families: args.p_phone !== PHONE ? [] : w.families.filter((f) => f.status !== "declined").map((f) => ({
            consent_id: f.id, status: f.status, family_id: f.id, user_id: f.status === "pending" ? null : MOM, name: "Mom",
            owner_id: f.owner, owner_name: f.owner, asked_time: "08:00", consent_sent_at: f.askedAt,
            timezone: "UTC", schedule_type: "daily", custom_schedule: null, open_requests: f.open,
          })).sort((a, b) => b.consent_sent_at.localeCompare(a.consent_sent_at)),
        });
      case "claim_sms_inbound": {
        const sid = String(args.p_sid);
        const seen = w.inbound.get(sid);
        if (!seen) {
          w.inbound.set(sid, { status: "processing", received_at: new Date().toISOString(), kind: String(args.p_kind) });
          return ok({ state: "new" });
        }
        if (seen.status === "done") return ok({ state: "duplicate" });
        if (seen.status === "processing") return ok({ state: "busy" });
        return ok({ state: "retry", received_at: seen.received_at });
      }
      case "record_sms_opt_out":
        w.optedOut = true;
        for (const f of w.families) {
          if (f.status === "active") Object.assign(f, { status: "stopped", told: false });
          if (f.status === "pending") f.status = "declined";
        }
        return ok(notices("stopped"));
      case "record_sms_opt_in":
        w.optedOut = false;
        for (const f of w.families) if (f.status === "stopped") Object.assign(f, { status: "active", told: false });
        return ok(notices("active"));
      case "account_for_phone":
        return ok(w.account);
      case "accept_text_consent": {
        assertEquals(args.p_user_id, w.account);
        const f = w.families.find((x) => x.id === args.p_consent_id)!;
        if (w.accept === "joined") Object.assign(f, { status: "active", told: false });
        return ok({ status: w.accept });
      }
    }
    throw new Error(`unexpected rpc ${name}`);
  }

  function db(call: Call): Reply {
    const failed = w.fail(call);
    if (failed) return failed;
    const { method, target, query } = call;
    const body = call.body as Row;
    if (target.startsWith("rpc/")) return rpc(target.slice(4), body);
    const f = byId(query.get("family_id"));
    switch (target) {
      case "families":
        return ok({ owner_id: byId(query.get("id"))!.owner, mode: "family" });
      case "family_members":
        return ok(query.get("role") === "eq.viewer" ? [] : { id: `member-${f!.id}`, role: "receiver", status: "active" });
      case "users":
        return ok({ display_name: "Mom", timezone: "UTC", phone: null });
      case "receiver_settings":
        return ok({ sms_escalation_enabled: false, notify_owner_on_checkin: true });
      case "push_tokens":
        return method === "GET" ? ok([{ token: (query.get("user_id") ?? "").slice(3), platform: "ios" }]) : { status: 204, body: null };
      case "checkins":
        if (method === "POST") {
          w.checkins.push({ id: `checkin-${w.checkins.length + 1}`, ...body });
          return { status: 201, body: w.checkins.at(-1) };
        }
        return ok(
          query.has("id")
            ? w.checkins.find((c) => `eq.${c.id}` === query.get("id")) ?? null
            : w.checkins.filter((c) => `eq.${c.family_id}` === query.get("family_id")),
        );
      case "alerts":
        if (method === "POST") {
          w.alerts.push({ id: `alert-${w.alerts.length + 1}`, created_at: new Date().toISOString(), ...body });
          return { status: 201, body: w.alerts.at(-1) };
        }
        if (method === "PATCH") Object.assign(w.alerts.find((a) => `eq.${a.id}` === query.get("id"))!, body);
        return ok(w.alerts.filter((a) =>
          `eq.${a.family_id}` === query.get("family_id") && `eq.${a.type}` === query.get("type")
        ));
      case "checkin_requests":
        if (method === "GET") return ok(f!.open);
        f!.open = f!.open.filter((r) => query.has("id") && !query.get("id")!.includes(r.id));
        return { status: 204, body: null };
      case "sms_consents": {
        const consent = byId(query.get("id"))!;
        if (body.owner_told_at) consent.told = true;
        if (body.status) consent.status = body.status as TestFamily["status"];
        if (body.consent_sent_at) consent.askedAt = String(body.consent_sent_at);
        return { status: 204, body: null };
      }
      case "sms_inbound":
        w.inbound.get(query.get("message_sid")!.slice(3))!.status = String(body.status);
        return { status: 204, body: null };
      case "sms_opt_outs":
        return ok(w.optedOut && query.get("phone") === `eq.${PHONE}` ? [{ phone: PHONE }] : []);
    }
    return method === "GET" ? ok([]) : { status: 201, body: null };
  }

  function http(url: URL, init: RequestInit): Response {
    if (url.host === "api.twilio.com") {
      const form = new URLSearchParams(String(init.body));
      w.texts.push({ to: form.get("To")!, body: form.get("Body")! });
      return Response.json({ sid: "x" }, { status: 201 });
    }
    const to = url.pathname.split("/").pop()!;
    if (w.unreachable.has(to)) return Response.json({ reason: "InternalServerError" }, { status: 500 });
    const payload = JSON.parse(String(init.body));
    w.pushes.push({ to, title: payload.aps.alert.title, type: payload.type });
    return new Response(null);
  }
  return Object.assign(w, { db, http });
}
type World = ReturnType<typeof world>;

let sids = 0;
/** Sends one text to the route; returns what it answered and what went out because of it. */
async function text(w: World, body: string, o: { sid?: string; from?: string; signature?: string; extra?: Row } = {}) {
  const form = new URLSearchParams({
    MessageSid: o.sid ?? `SM${++sids}`, From: o.from ?? PHONE, To: "+15005550006", Body: body, ...(o.extra as Record<string, string>),
  });
  w.texts = [];
  w.pushes = [];
  const { result, calls } = await quietly(() =>
    withFakeDb(env, w.db, async () => {
      const { handleTwilioInbound } = await import("./index.ts");
      const res = await handleTwilioInbound(
        new Request("http://edge.test/twilio-inbound", {
          method: "POST",
          headers: { "X-Twilio-Signature": o.signature ?? await signTwilioRequest("made-up", URL_, form) },
          body: form.toString(),
        }),
      );
      return { status: res.status, body: await res.text() };
    }, (url, init) => {
      if (url.host === "db.test") throw new Error("unreachable");
      return w.http(url, init);
    })
  );
  return { ...result, calls: calls.length, replies: w.texts.map((t) => t.body), to: w.texts.map((t) => t.to), pushes: w.pushes };
}

// --- signature -------------------------------------------------------------

Deno.test("without a valid signature nothing happens at all", async () => {
  const w = world([family(FAMILY_A, "anna", { open: [prompt(5)] })]);
  for (const signature of ["", "bm90IGl0", await signTwilioRequest("made-up", URL_, new URLSearchParams({ Body: "OK" }))]) {
    const r = await text(w, "HELP", { signature });
    assertEquals([r.status, r.calls, r.replies, r.pushes], [403, 0, [], []]);
  }
});

Deno.test("a number nobody knows gets no answer, and leaves no trace", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  for (const body of ["OK", "HELP", "hello"]) {
    const r = await text(w, body, { from: "+15005550099" });
    assertEquals([r.status, r.replies, r.pushes], [200, [], []]);
  }
  assertEquals([w.inbound.size, w.checkins.length], [0, 0]);
  const stop = await text(w, "STOP", { from: "+15005550099" });
  assertEquals([stop.status, stop.replies, w.optedOut], [200, [], true], "its STOP is recorded: it may be a viewer's");
});

// --- checking in -------------------------------------------------------------

Deno.test("OK, YES, FINE and 1 check in for the open window, as a tap in the app would", async () => {
  for (const body of ["OK", "yes", "Fine.", "1"]) {
    const w = world([family(FAMILY_A, "anna", { open: [prompt(5, "08:00")] })]);
    const r = await text(w, body);
    assertEquals(r.status, 200);
    const [{ receiver_id, family_id, slot_key, response_type, source }, ...rest] = w.checkins;
    assertEquals(rest, []);
    assertEquals([receiver_id, family_id, slot_key, response_type, source], [MOM, FAMILY_A, "08:00", "ok", "notification"]);
    assertEquals(w.families[0].open, [], "the request is answered");
    assertEquals(r.pushes.map((p) => [p.to, p.type]), [["anna", "checkin_confirmed"]]);
    assertEquals(r.replies, ["Daily OK: Thank you! Anna can see you're OK."]);
    assertEquals(r.to, [PHONE]);
  }
});

Deno.test("the same text delivered twice is one check-in and one answer", async () => {
  const w = world([family(FAMILY_A, "anna", { open: [prompt(5)] })]);
  await text(w, "OK", { sid: "SMsame" });
  const again = await text(w, "OK", { sid: "SMsame" });
  assertEquals([again.status, again.replies, again.pushes, w.checkins.length], [200, [], [], 1]);
  const second = await text(w, "ok");
  assertEquals([second.replies.length, second.pushes, w.checkins.length], [1, [], 1], "a second OK is not a second check-in");
});

Deno.test("a check-in that could not be stored is asked for again, and is not thanked for", async () => {
  const w = world([family(FAMILY_A, "anna", { open: [prompt(30, "08:00")] })]);
  w.fail = (c) => c.target === "checkins" && c.method === "POST" ? { status: 503, body: { message: "down" } } : undefined;
  const first = await text(w, "OK", { sid: "SMlate" });
  assertEquals([first.status, first.replies, w.families[0].open.length], [503, [], 1]);

  // Delivered again two hours on. By then the evening prompt has gone out.
  w.fail = () => undefined;
  w.inbound.get("SMlate")!.received_at = minutesAgo(20);
  w.families[0].open.push(prompt(1, "20:00"));
  const again = await text(w, "OK", { sid: "SMlate" });
  assertEquals([again.status, again.replies.length], [200, 1]);
  assertEquals(w.checkins[0].slot_key, "08:00");
  assert(Math.abs(Date.parse(String(w.checkins[0].checked_in_at)) - Date.parse(minutesAgo(20))) < 5000, "when it was sent");
  assertEquals(w.families[0].open.map((r) => r.slot_key), ["20:00"], "it does not answer what was asked later (TOP-008)");
});

Deno.test("a delivery that overtakes the first one waits its turn", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  w.inbound.set("SMbusy", { status: "processing", received_at: minutesAgo(0), kind: "ok" });
  assertEquals((await text(w, "OK", { sid: "SMbusy" })).status, 503);
  assertEquals(w.checkins, []);
});

Deno.test("before migration 00064 a text is refused for redelivery, not dropped", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  w.fail = (c) => c.target === "rpc/text_context" ? { status: 404, body: { code: "PGRST202", message: "no function" } } : undefined;
  assertEquals((await text(w, "OK")).status, 503);
});

Deno.test("a text that means nothing is asked about once an hour", async () => {
  const w = world([family(FAMILY_A, "anna", { open: [prompt(5)] })]);
  const first = await text(w, "what is this");
  assertStringIncludes(first.replies[0], "Reply OK if you're fine");
  assertEquals((await text(w, "I am driving")).replies, []);
  assertEquals([w.checkins.length, w.families[0].open.length], [0, 1], "and is not a check-in");
});

// --- consent -------------------------------------------------------------------

Deno.test("nothing but YES starts it", async () => {
  const w = world([family(FAMILY_A, "anna", { status: "pending" })]);
  for (const body of ["OK", "1", "fine", "who is this?"]) {
    const r = await text(w, body);
    assertEquals([w.families[0].status, w.checkins.length, r.pushes], ["pending", 0, []], body);
  }
  const help = await text(w, "HELP");
  assertStringIncludes(help.replies[0], "Reply YES to agree or STOP to opt out");
  assertEquals(w.alerts, []);
});

Deno.test("YES makes the account and the membership, and tells the owner", async () => {
  const w = world([family(FAMILY_A, "anna", { status: "pending" })]);
  const created: Row[] = [];
  const db = w.db;
  // GoTrue shares the host with the database.
  w.db = (call) => {
    if (!call.target.includes("auth/v1/admin/users")) return db(call);
    created.push(call.body as Row);
    w.account = MOM;
    return { status: 200, body: { id: MOM } };
  };
  const r = await text(w, "Yes");
  assertEquals(created, [{
    phone: PHONE,
    phone_confirm: false,
    user_metadata: { display_name: "Mom" },
    app_metadata: { created_for: "text_checkins" },
  }]);
  assertEquals([w.families[0].status, r.replies.length], ["active", 1]);
  assertStringIncludes(r.replies[0], "every day around 8:00 AM");
  assertEquals(r.pushes.map((p) => [p.to, p.type]), [["anna", "text_checkins_agreed"]]);
  assertEquals(w.checkins, [], "agreeing is not a check-in");
});

Deno.test("a YES when the last seat is gone says so to both", async () => {
  const w = world([family(FAMILY_A, "anna", { status: "pending" })]);
  w.account = MOM;
  w.accept = "limit_reached";
  const r = await text(w, "YES");
  assertStringIncludes(r.replies[0], "can't start yet");
  assertEquals(r.pushes.map((p) => p.type), ["text_checkins_no_room"]);
});

Deno.test("NO is remembered", async () => {
  const w = world([family(FAMILY_A, "anna", { status: "pending" })]);
  const r = await text(w, "No");
  assertEquals([w.families[0].status, r.pushes[0].type], ["declined", "text_checkins_declined"]);
});

// --- STOP and START ------------------------------------------------------------

Deno.test("STOP is recorded, ends the check-ins and tells the owner, once", async () => {
  const w = world([family(FAMILY_A, "anna", { open: [prompt(5)] })]);
  const r = await text(w, "STOP");
  assertEquals([r.status, w.optedOut, w.families[0].status], [200, true, "stopped"]);
  assertEquals(r.replies, [], "Twilio confirms a STOP itself");
  assertEquals(r.pushes, [{ to: "anna", title: "Check-ins have stopped", type: "text_checkins_stopped" }]);
  assertEquals(w.alerts.map((a) => [a.type, a.family_id]), [["text_checkins_stopped", FAMILY_A]]);
  assertEquals(w.families[0].open, [], "nobody is alerted about a check-in that was called off");
  assertEquals((await text(w, "STOP")).pushes, []);
  const ok = await text(w, "OK");
  assertEquals([ok.replies, w.checkins], [[], []], "no texts to someone who stopped them");
});

Deno.test("if the owner cannot be told about a STOP, the open check-in goes on to escalate", async () => {
  const w = world([family(FAMILY_A, "anna", { open: [prompt(5)] })]);
  w.unreachable.add("anna");
  const r = await text(w, "STOP");
  assertEquals([r.status, w.families[0].status, w.families[0].open.length, w.families[0].told], [200, "stopped", 1, false]);
  w.unreachable.clear();
  assertEquals((await text(w, "STOP")).pushes.length, 1, "and the next STOP tells them");
});

Deno.test("START after STOP brings the check-ins back; so does YES, as at Twilio", async () => {
  for (const body of ["START", "YES"]) {
    const w = world([family(FAMILY_A, "anna")]);
    await text(w, "STOP");
    const r = await text(w, body);
    assertEquals([w.optedOut, w.families[0].status], [false, "active"], body);
    assertEquals(r.pushes.map((p) => p.type), ["text_checkins_resumed"]);
    assertStringIncludes(r.replies[0], "with anna are on again");
    w.families[0].open = [prompt(1)];
    await text(w, "OK");
    assertEquals(w.checkins.length, 1);
  }
});

Deno.test("START does not claim that check-ins are on when the owner had turned them off", async () => {
  const w = world([family(FAMILY_A, "anna", { paused: true })]);
  await text(w, "STOP");
  const r = await text(w, "START");
  assertEquals(r.pushes.map((p) => p.title), ["Check-ins are still off"]);
  assertEquals(r.replies.length, 1);
  assertStringIncludes(r.replies[0], "are turned off at the moment");
});

Deno.test("after STOP only what Twilio takes as START brings the texts back", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  await text(w, "STOP");
  await text(w, "yes I'm fine thanks");
  assertEquals([w.optedOut, w.families[0].status], [true, "stopped"]);
});

Deno.test("an owner told at the second STOP has one alert in the app, not two", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  w.unreachable.add("anna");
  await text(w, "STOP");
  await text(w, "STOP");
  assertEquals(w.alerts.length, 1);
});

// --- help ------------------------------------------------------------------------

Deno.test("HELP and distress alert the family through the urgent path, after an OK too", async () => {
  for (const body of ["HELP", "I fell and can't get up"]) {
    const w = world([family(FAMILY_A, "anna", { open: [prompt(5)] })]);
    await text(w, "OK");
    const r = await text(w, body);
    assertEquals(r.pushes.map((p) => [p.to, p.title, p.type]), [["anna", "Help Requested", "need_help"]]);
    assertEquals(w.checkins.map((c) => c.response_type), ["ok", "need_help"]);
    assertStringIncludes(r.replies[0], "We told anna that you need help. If this is an emergency, call 911");
    // Typed again in panic: the family has it, so no second alert, but an answer.
    const again = await text(w, "help");
    assertEquals([again.pushes, again.replies.length, w.alerts.length], [[], 1, 1]);
  }
});

Deno.test("CALL ME asks the family to call", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  const r = await text(w, "please call me");
  assertEquals(r.pushes[0].type, "call_me");
  assertStringIncludes(r.replies[0], "asked anna to call you");
});

Deno.test("a call for help that reaches nobody is tried again, and then says so", async () => {
  const w = world([family(FAMILY_A, "anna", { open: [prompt(5)] })]);
  w.unreachable.add("anna");
  const r = await text(w, "HELP");
  assertEquals([r.status, r.replies.length], [200, 1]);
  assertStringIncludes(r.replies[0], "We could NOT reach anna. Please call them yourself.");
  assertEquals([w.alerts.length, w.families[0].open.length], [1, 1], "one alert row, and escalation goes on");
});

Deno.test("HELP still works after STOP", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  await text(w, "STOP");
  const r = await text(w, "HELP");
  assertEquals([r.pushes.map((p) => p.type), r.replies], [["need_help"], []]);
});

const down: Reply = { status: 503, body: { message: "down" } };

Deno.test("HELP while its record cannot be written still alerts the family", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  w.fail = (c) => c.target === "rpc/claim_sms_inbound" ? down : undefined;
  const r = await text(w, "HELP");
  assertEquals([r.status, r.pushes.map((p) => p.type)], [200, ["need_help"]]);
  assertEquals((await text(w, "OK")).status, 503, "anything else waits for redelivery");
});

Deno.test("HELP whose first attempt died with a restart is handled, not put off", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  w.inbound.set("SMdied", { status: "processing", received_at: minutesAgo(0), kind: "help" });
  const r = await text(w, "HELP", { sid: "SMdied" });
  assertEquals([r.status, r.pushes.map((p) => p.type), r.replies.length], [200, ["need_help"], 1]);
});

Deno.test("HELP while the database is down is never met with silence", async () => {
  const w = world([family(FAMILY_A, "anna")]);
  let failures = Infinity;
  w.fail = (c) => c.target === "rpc/text_context" && failures-- > 0 ? down : undefined;
  const r = await text(w, "HELP");
  assertEquals([r.status, r.replies.length], [503, 1]);
  assertStringIncludes(r.replies[0], "We could NOT reach your family. Please call them yourself.");
  failures = 1;
  assertEquals((await text(w, "HELP")).pushes.map((p) => p.type), ["need_help"], "one failed read is tried again");
});

Deno.test("someone who moved to the app and texts the old number is still heard", async () => {
  const w = world([family(FAMILY_A, "anna", { status: "ended", open: [prompt(5)] })]);
  await text(w, "OK");
  assertEquals([w.checkins.map((c) => c.response_type), w.families[0].open], [["ok"], []]);
  assertEquals((await text(w, "HELP")).pushes.map((p) => p.type), ["need_help"]);
});

// --- one number, two families -----------------------------------------------------

Deno.test("two families: OK answers each that asked, HELP and STOP go to both", async () => {
  const w = world([family(FAMILY_A, "anna", { open: [prompt(5)] }), family(FAMILY_B, "ben", { open: [prompt(3)] })]);
  const both = await text(w, "OK");
  assertEquals(w.checkins.map((c) => c.family_id).sort(), [FAMILY_A, FAMILY_B]);
  assertEquals(both.replies.length, 1);
  assertStringIncludes(both.replies[0], "Anna and ben");

  w.checkins = [];
  w.families[1].open = [prompt(1)];
  await text(w, "OK");
  assertEquals(w.checkins.map((c) => c.family_id), [FAMILY_B], "only the one whose window is open");

  const help = await text(w, "HELP");
  assertEquals(help.pushes.map((p) => p.to).sort(), ["anna", "ben"]);
  const stop = await text(w, "STOP");
  assertEquals(stop.pushes.map((p) => p.to).sort(), ["anna", "ben"]);
});

Deno.test("one of two families cannot be reached: the other is not alerted twice", async () => {
  const w = world([family(FAMILY_A, "anna"), family(FAMILY_B, "ben")]);
  w.unreachable.add("ben");
  const r = await text(w, "HELP");
  assertEquals(r.pushes.map((p) => p.to), ["anna"]);
  assertStringIncludes(r.replies[0], "We told anna that you need help");
});

Deno.test("two families: a YES goes to what was asked last", async () => {
  // Ben asked after Anna's prompt.
  const asked = world([family(FAMILY_A, "anna"), family(FAMILY_B, "ben", { status: "pending", askedAt: minutesAgo(2) })]);
  await text(asked, "YES");
  assertEquals([asked.families[1].status, asked.checkins], ["active", []]);

  // Anna's prompt came after Ben's question: a check-in, and Ben's is asked again.
  const prompted = world([
    family(FAMILY_A, "anna", { open: [prompt(2)] }),
    family(FAMILY_B, "ben", { status: "pending", askedAt: minutesAgo(60) }),
  ]);
  const r = await text(prompted, "YES");
  assertEquals([prompted.families[1].status, prompted.checkins.map((c) => c.family_id)], ["pending", [FAMILY_A]]);
  assertStringIncludes(r.replies.find((t) => t.includes("agree"))!, "ben would like to check on you");
  await text(prompted, "YES");
  assertEquals(prompted.families[1].status, "active");
});
