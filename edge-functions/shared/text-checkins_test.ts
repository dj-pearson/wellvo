import { assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import { withFakeDb } from "./fake-db_fixture.ts";
import type { Call, Reply } from "./fake-db_fixture.ts";
import { quietly } from "./email_fixture.ts";
import type { AuthResult } from "./auth.ts";

// TOP-015. Prompts, reminders and "check on them now" for someone who checks in by text.

const MOM = "11111111-1111-4111-8111-111111111111";
const FAMILY = "22222222-2222-4222-8222-222222222222";
const PHONE = "+15005550010";
const env = {
  TEXT_CHECKINS_ENABLED: "true",
  TWILIO_ACCOUNT_SID: "test",
  TWILIO_AUTH_TOKEN: "test",
  TWILIO_FROM_NUMBER: "+15005550006",
};
const service: AuthResult = { authenticated: true, isServiceRole: true };
const onTexts: Reply = { status: 200, body: { phone: PHONE, active: true, owner_name: "Anna" } };
const stopped: Reply = { status: 200, body: { phone: PHONE, active: false, owner_name: "Anna" } };
const notMigrated: Reply = { status: 404, body: { code: "PGRST202", message: "Could not find the function" } };
const down: Reply = { status: 503, body: { message: "starting up" } };

const handlers = {
  prompt: async (body: Record<string, unknown> = {}) =>
    (await import("../functions/send-checkin-notification/index.ts")).handleSendCheckinNotification(
      post({ receiver_id: MOM, family_id: FAMILY, type: "scheduled", ...body }), service),
  reminder: async (body: Record<string, unknown> = {}) =>
    (await import("../functions/escalation-tick/index.ts")).handleEscalationTick(
      post({ request_id: "request", receiver_id: MOM, family_id: FAMILY, escalation_step: 1, ...body }), service),
  now: async () =>
    (await import("../functions/on-demand-checkin/index.ts")).handleOnDemandCheckin(
      post({ receiver_id: MOM, family_id: FAMILY }), service),
};
const post = (body: unknown) => new Request("http://edge.test", { method: "POST", body: JSON.stringify(body) });

async function run(
  handler: keyof typeof handlers,
  o: { channel?: Reply; flag?: string; twilio?: Response; replies?: (c: Call) => Reply | undefined; body?: Record<string, unknown> } = {},
) {
  const texts: { to: string | null; body: string }[] = [];
  const rows: Record<string, unknown> = {
    families: { owner_id: "owner", mode: "family" },
    family_members: { id: "member", role: "receiver", status: "active" },
    users: { display_name: "Mom", phone: "+15005550099" },
    receiver_settings: { grace_period_minutes: 30, receiver_mode: "standard", sms_escalation_enabled: true },
    checkin_requests: { id: "request", slot_key: null, status: "pending", type: "scheduled", checkin_request_id: "request" },
    notification_log: [],
    push_tokens: [],
  };
  const { result, calls } = await quietly(() =>
    withFakeDb({ ...env, TEXT_CHECKINS_ENABLED: o.flag ?? "true" }, (c) => {
      const custom = o.replies?.(c);
      if (custom) return custom;
      if (c.target === "rpc/text_channel_for") return o.channel ?? onTexts;
      if (c.method === "GET" || c.target === "checkin_requests") return { status: 200, body: rows[c.target] ?? [] };
      return { status: 204, body: null };
    }, async () => {
      const res = await handlers[handler](o.body);
      return { status: res.status, body: await res.json() };
    }, (url, init) => {
      assertEquals(url.host, "api.twilio.com", "a text receiver is never pushed to");
      const form = new URLSearchParams(String(init.body));
      texts.push({ to: form.get("To"), body: form.get("Body")! });
      return o.twilio?.clone() ?? Response.json({ sid: "x" }, { status: 201 });
    })
  );
  const logged = calls.filter((c) => c.target === "notification_log" && c.method !== "GET").map((c) => c.body as Record<string, unknown>);
  return { ...result, texts, calls, logged };
}

Deno.test("a scheduled prompt is a text to the number that agreed, sent once", async () => {
  const r = await run("prompt");
  assertEquals([r.status, r.texts.length, r.texts[0].to], [200, 1, PHONE]);
  assertStringIncludes(r.texts[0].body, "check-in with Anna. Reply OK");
  assertEquals(r.logged.map((l) => [l.checkin_request_id, l.type, l.status, l.next_retry_at]), [["request", "checkin_reminder", "sent", null]]);

  // The outbox did not hear the answer and calls again.
  const again = await run("prompt", {
    replies: (c) => c.target === "notification_log" && c.method === "GET" ? { status: 200, body: [{ id: "log" }] } : undefined,
  });
  assertEquals([again.status, again.texts, again.logged], [200, [], []]);
});

Deno.test("a text that failed is retried only if that can help", async () => {
  const busy = await run("prompt", { twilio: Response.json({ code: 20500, message: "internal" }, { status: 500 }) });
  assertEquals([busy.status, busy.logged[0].status, typeof busy.logged[0].next_retry_at], [200, "failed", "string"]);
  const never = await run("prompt", { twilio: Response.json({ code: 21610, message: "unsubscribed" }, { status: 400 }) });
  assertEquals([never.status, never.logged[0].status, never.logged[0].next_retry_at], [200, "failed", null]);
});

Deno.test("a retry that gets through ends the retries", async () => {
  const body = { is_retry: true, notification_log_id: "log" };
  const replies = (c: Call): Reply | undefined =>
    c.target === "notification_log" && c.method === "GET" ? { status: 200, body: [{ checkin_request_id: "request" }] } : undefined;
  const r = await run("prompt", { body, replies });
  assertEquals([r.texts.length, r.logged], [1, [{ status: "sent", error_message: null, next_retry_at: null }]]);
});

Deno.test("nobody is texted after STOP", async () => {
  for (const handler of ["prompt", "reminder", "now"] as const) {
    const r = await run(handler, { channel: stopped });
    assertEquals([handler, r.texts], [handler, []]);
    if (handler === "now") {
      assertEquals(r.status, 409);
      assertEquals(r.calls.filter((c) => c.target === "checkin_requests"), [], "no request that could only be missed");
    } else assertEquals(r.status, 200);
  }
});

Deno.test("when the channel cannot be read, the outbox calls again", async () => {
  for (const handler of ["prompt", "reminder"] as const) {
    const r = await run(handler, { channel: down });
    assertEquals([handler, r.status, r.texts], [handler, 503, []]);
  }
});

Deno.test("the step 1 reminder is a text, and is recorded", async () => {
  const r = await run("reminder");
  assertEquals([r.status, r.texts.map((t) => t.to)], [200, [PHONE]]);
  assertStringIncludes(r.texts[0].body, "We haven't heard from you yet. Reply OK so Anna knows");
  assertEquals(r.logged.length, 1);
  const failed = await run("reminder", { twilio: Response.json({ message: "internal" }, { status: 500 }) });
  assertEquals(failed.status, 503, "and is asked for again when it failed");
});

Deno.test("an owner checking on them now sends a text", async () => {
  const r = await run("now");
  assertEquals([r.status, r.body.device_reached, r.texts.length], [200, true, 1]);
  assertStringIncludes(r.texts[0].body, "Anna is checking on you now");
  assertEquals(r.body.channel, "sms");

  const failed = await run("now", { twilio: Response.json({ code: 20500, message: "internal" }, { status: 500 }) });
  assertEquals([failed.status, failed.body.device_reached, failed.body.channel], [200, false, "sms"]);
});

Deno.test("with the flag off nothing here reads or sends anything", async () => {
  for (const flag of ["", "false", "0"]) {
    for (const handler of ["prompt", "reminder", "now"] as const) {
      const r = await run(handler, { flag });
      assertEquals([handler, r.texts], [handler, []]);
      assertEquals(r.calls.filter((c) => c.target.startsWith("rpc/text") || c.target.startsWith("sms_")), []);
    }
  }
});

Deno.test("before migration 00064 everyone is an app user", async () => {
  // As with no text receiver at all: this one has no device.
  for (const handler of ["prompt", "reminder"] as const) {
    const before = await run(handler, { channel: notMigrated });
    const off = await run(handler, { flag: "" });
    assertEquals([handler, before.status, before.body, before.texts], [handler, off.status, off.body, []]);
  }
});

Deno.test("redeeming an app invite moves a text receiver to the app", async () => {
  for (const [flag, moves] of [["true", 1], ["", 0]] as const) {
    const { result, calls } = await withFakeDb({ ...env, TEXT_CHECKINS_ENABLED: flag }, (c) => ({
      status: 200,
      body: c.target === "rpc/redeem_invite" ? { status: "already_member", family_id: FAMILY } : true,
    }), async () => await (await import("./join-family.ts")).redeemInvite("invite", MOM, "UTC"));
    assertEquals(result?.status, "already_member");
    assertEquals(
      calls.filter((c) => c.target === "rpc/move_text_receiver_to_app").map((c) => c.body),
      moves ? [{ p_family_id: FAMILY, p_user_id: MOM }] : [],
    );
  }
});

Deno.test("someone who answered while the prompt was on its way is not asked", async () => {
  const r = await run("prompt", { replies: (c) => c.target === "checkin_requests" ? { status: 200, body: [] } : undefined });
  assertEquals([r.status, r.texts, r.logged], [200, [], []]);
});
