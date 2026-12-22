import { assert, assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Call, Reply } from "../../shared/fake-db_fixture.ts";
import { EMAIL_ENV, fakeEmail } from "../../shared/email_fixture.ts";

// TOP-013. What each stage sends, and what a retry does not send again. Which
// invites and hours qualify is decided in SQL: supabase/tests/test_invite_nudges.sql.

/** A key made up for this run. */
const key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", key.privateKey));
const ENV = {
  TWILIO_ACCOUNT_SID: "test",
  TWILIO_AUTH_TOKEN: "test",
  TWILIO_FROM_NUMBER: "+15005550006",
  APNS_KEY_ID: "KEY",
  APNS_TEAM_ID: "TEAM",
  APNS_PRIVATE_KEY: btoa(
    `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...der))}\n-----END PRIVATE KEY-----`,
  ),
};
const TEXTS_ON = { INVITE_REMINDER_SMS_ENABLED: "true" };
const INVITE = "11111111-1111-4111-8111-111111111111";
const TOKEN = "f00dfeed".repeat(8);
const CODE = "482913";
const LINK = `https://dailyok.net/invite/${TOKEN}?code=${CODE}`;

const ok = (body: unknown): Reply => ({ status: 200, body });

/** Remembers between requests what the real tables would. */
class World {
  env: Record<string, string> = { ...ENV, ...EMAIL_ENV };
  mail = fakeEmail();
  devices = ["phone"];
  /** What start_invite_nudge() answers; null: it says go. */
  start: Reply | null = null;
  tokens: Reply | null = null;
  apns = () => new Response(null);
  twilio = () => Response.json({ sid: "x" }, { status: 201 });
  // deno-lint-ignore no-explicit-any
  pushes: { device: string; payload: any; collapse: string | null }[] = [];
  texts: { to: string; body: string }[] = [];
  outcomes: unknown[] = [];
  private pushed = false;
  private texted = false;

  db = (call: Call): Reply => {
    const { target, method, body } = call;
    if (target === "rpc/start_invite_nudge") {
      if (this.start) return this.start;
      const { p_stage } = body as { p_stage: number };
      if (p_stage === 48 && this.texted) return ok({ send: false, reason: "already_texted" });
      if (p_stage === 48) this.texted = true;
      return ok({
        send: true, owner_id: "owner", owner_name: "Sam", receiver_name: "Dad",
        phone: p_stage === 48 ? "+15550100001" : null, token: TOKEN, pairing_code: CODE,
        push_sent: this.pushed, text_id: p_stage === 48 ? "text" : null,
      });
    }
    if (target === "push_tokens" && method === "GET") {
      return this.tokens ?? ok(this.devices.map((token) => ({ token, platform: "ios" })));
    }
    if (target === "invite_nudges" && method === "PATCH") this.pushed = true;
    if (target === "invite_reminder_texts") this.outcomes.push((body as { outcome: string }).outcome);
    return this.mail.db(call) ?? { status: 204, body: null };
  };

  http = (url: URL, init: RequestInit): Response => {
    if (url.host === "api.resend.com") return this.mail.http(url, init);
    if (url.host === "api.twilio.com") {
      const form = new URLSearchParams(String(init.body));
      this.texts.push({ to: form.get("To")!, body: form.get("Body")! });
      return this.twilio();
    }
    this.pushes.push({
      device: url.pathname.split("/").pop()!,
      payload: JSON.parse(String(init.body)),
      collapse: new Headers(init.headers).get("apns-collapse-id"),
    });
    return this.apns();
  };

  async nudge(stage: unknown, invite_id: unknown = INVITE) {
    const printed: string[] = [];
    const saved = { ...console };
    console.error = console.log = console.warn = console.info = (...args: unknown[]) => void printed.push(args.join(" "));
    try {
      const { result, calls } = await withFakeDb(this.env, this.db, async () => {
        const { handleInviteNudge } = await import("./index.ts");
        const res = await handleInviteNudge(
          new Request("http://edge.test/", { method: "POST", body: JSON.stringify({ invite_id, stage }) }),
          { authenticated: true, isServiceRole: true },
        );
        return { status: res.status, text: await res.text() };
      }, this.http);
      // Nowhere but the message itself: not the answer, the logs or any table. Asking
      // whether the number replied STOP (shared/sms-opt-out.ts) stores nothing.
      const stored = calls.filter((c) => !(c.target === "sms_opt_outs" && c.method === "GET"));
      const kept = [result.text, ...printed, ...stored.map((c) => c.query + JSON.stringify(c.body ?? null))].join("\n");
      for (const secret of [TOKEN, CODE, "5550100001"]) assert(!kept.includes(secret), `leaked in ${kept}`);
      return { status: result.status, body: JSON.parse(result.text), calls };
    } finally {
      Object.assign(console, saved);
    }
  }
}

Deno.test("24 hours: the owner gets a push and an email with the working invite", async () => {
  const w = new World();
  const { status, body } = await w.nudge(24);
  assertEquals([status, body], [200, { sent: true, push: "sent", email: "sent" }]);
  assertEquals(w.pushes.length, 1);
  assertEquals(w.pushes[0].payload.aps.alert.title, "Dad hasn't set up Daily OK yet");
  assert(!JSON.stringify(w.pushes[0].payload).includes(CODE));
  assertEquals(w.mail.requests.length, 1);
  const email = w.mail.requests[0];
  assertEquals([email.body.to, email.key], [["owner@example.test"], `invite_nudge/${INVITE}/24`]);
  for (const part of [email.body.text, email.body.html.replaceAll("&amp;", "&")]) assertStringIncludes(part, LINK);
  assertEquals(w.mail.events.map((e) => [e.category, e.kind, e.status]), [["lifecycle", "invite_nudge", "sent"]]);
  assertEquals(w.texts, []);
});

Deno.test("72 hours: both offer the setup code, and it is a separate email", async () => {
  const w = new World();
  await w.nudge(24);
  assertEquals((await w.nudge(72)).status, 200);
  // The fake keeps one flag for all stages, so only the email counts twice here.
  assertEquals(w.mail.requests.map((r) => r.key), [`invite_nudge/${INVITE}/24`, `invite_nudge/${INVITE}/72`]);
  assertStringIncludes(w.mail.requests[1].body.text, `read out this setup code: ${CODE}`);

  const fresh = new World();
  await fresh.nudge(72);
  assertStringIncludes(fresh.pushes[0].payload.aps.alert.body, CODE);
});

Deno.test("48 hours: one text to the receiver, and nothing to the owner", async () => {
  const w = new World();
  Object.assign(w.env, TEXTS_ON);
  assertEquals((await w.nudge(48)).body, { sent: true, reason: "sent" });
  assertEquals((await w.nudge(48)).body, { sent: false, reason: "already_texted" });
  assertEquals(w.texts.map((t) => t.to), ["+15550100001"]);
  assertStringIncludes(w.texts[0].body, LINK);
  assertEquals([w.outcomes, w.pushes, w.mail.requests], [["sent"], [], []]);
});

Deno.test("texts are off unless the switch says exactly true", async () => {
  for (const value of [undefined, "", "false", "1"]) {
    const w = new World();
    if (value !== undefined) w.env.INVITE_REMINDER_SMS_ENABLED = value;
    const { status, body, calls } = await w.nudge(48);
    assertEquals([status, body.reason, w.texts, calls.length], [200, "texts_off", [], 0]);
  }
});

Deno.test("STOP is recorded, and no refused or lost text is tried again", async () => {
  const twilio = (status: number, code: number) => () => Response.json({ code, message: "about +15550100001" }, { status });
  const cases: [() => Response, string][] = [
    [twilio(400, 21610), "opted_out"],
    [twilio(400, 21614), "failed"],
    [twilio(503, 20503), "failed"],
    [() => {
      throw new Error("connection reset");
    }, "failed"],
  ];
  for (const [answer, outcome] of cases) {
    const w = new World();
    Object.assign(w.env, TEXTS_ON);
    w.twilio = answer;
    assertEquals([(await w.nudge(48)).status, w.outcomes], [200, [outcome]]);
    await w.nudge(48);
    assertEquals(w.texts.length, 1, outcome);
  }
});

Deno.test("joined in between, or after 9pm: nothing is sent and nothing is retried", async () => {
  for (const reason of ["not_waiting", "quiet_hours", "opted_out"]) {
    for (const stage of [24, 48, 72]) {
      const w = new World();
      Object.assign(w.env, TEXTS_ON);
      w.start = ok({ send: false, reason });
      const { status, body } = await w.nudge(stage);
      assertEquals([status, body], [200, { sent: false, reason }]);
      assertEquals([w.pushes, w.texts, w.mail.requests], [[], [], []]);
    }
  }
});

Deno.test("a replay sends nothing twice", async () => {
  const w = new World();
  await w.nudge(24);
  assertEquals((await w.nudge(24)).status, 200);
  assertEquals([w.pushes.length, w.mail.requests.length], [1, 1]);
});

Deno.test("one channel down: retried, without repeating the other", async () => {
  const w = new World();
  w.mail.provider = () => Response.json({ name: "internal_server_error" }, { status: 500 });
  const first = await w.nudge(24);
  assertEquals([first.status, first.body.push, first.body.email], [503, "sent", "retry"]);
  w.mail.provider = () => Response.json({ id: "message" });
  assertEquals((await w.nudge(24)).status, 200);
  assertEquals([w.pushes.length, w.mail.requests.length], [1, 2]);
  // The provider refuses a repeated key with different bytes.
  assertEquals(w.mail.requests[0], w.mail.requests[1]);

  const v = new World();
  v.apns = () => Response.json({ reason: "InternalServerError" }, { status: 500 });
  assertEquals((await v.nudge(24)).status, 503);
  v.apns = () => new Response(null);
  assertEquals((await v.nudge(24)).status, 200);
  assertEquals([v.pushes.length, v.mail.requests.length], [2, 1]);
  assertEquals(v.pushes[0].collapse, `invite-nudge-${INVITE}`);
});

Deno.test("no email set up, no device, or a dead one is final", async () => {
  const noEmail = new World();
  noEmail.env = ENV;
  assertEquals((await noEmail.nudge(24)).body, { sent: true, push: "sent", email: "none" });

  const noDevice = new World();
  noDevice.devices = [];
  assertEquals((await noDevice.nudge(24)).body, { sent: true, push: "none", email: "sent" });

  const dead = new World();
  dead.apns = () => Response.json({ reason: "Unregistered" }, { status: 410 });
  const { status, body, calls } = await dead.nudge(24);
  assertEquals([status, body.push], [200, "failed"]);
  assert(calls.some((c) => c.target === "push_tokens" && c.method === "PATCH"), "token retired");
});

Deno.test("a database that cannot answer is retried", async () => {
  for (const code of ["PGRST202", "57P03"]) {
    const w = new World();
    w.start = { status: 404, body: { code, message: "x" } };
    assertEquals([(await w.nudge(24)).status, w.pushes, w.mail.requests], [503, [], []]);
  }
  const w = new World();
  w.tokens = { status: 503, body: { message: "starting up" } };
  assertEquals((await w.nudge(24)).status, 503);
});

Deno.test("a malformed request is refused before the database is asked", async () => {
  for (const [stage, id] of [[25, INVITE], ["24", INVITE], [24, "x"], [24, null]]) {
    const { status, calls } = await new World().nudge(stage, id);
    assertEquals([status, calls.length], [400, 0]);
  }
});
