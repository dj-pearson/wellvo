import { assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Reply } from "../../shared/fake-db_fixture.ts";
import { quietly } from "../../shared/email_fixture.ts";

// TOP-015. The seat limit itself is tested in test_00064_text_checkins.sql.

const FAMILY = "22222222-2222-4222-8222-222222222222";
const CONSENT = "33333333-3333-4333-8333-333333333333";
const env = { TEXT_CHECKINS_ENABLED: "true", TWILIO_ACCOUNT_SID: "test", TWILIO_AUTH_TOKEN: "test", TWILIO_FROM_NUMBER: "+15005550006" };
const pending: Reply = { status: 200, body: { status: "pending", consent_id: CONSENT, owner_name: "Anna", checkin_time: "09:00" } };

async function call(body: Record<string, unknown>, o: { userId?: string; service?: boolean; rpc?: Reply; twilio?: Response; consents?: unknown[] } = {}) {
  const texts: URLSearchParams[] = [];
  const { result, calls } = await quietly(() =>
    withFakeDb(env, (c) => {
      if (c.target.startsWith("rpc/")) return o.rpc ?? pending;
      if (c.target === "families") return { status: 200, body: [{ owner_id: "anna" }] };
      if (c.target === "sms_consents") return { status: 200, body: o.consents ?? [] };
      return { status: 200, body: [] };
    }, async () => {
      const { handleTextReceiver } = await import("./index.ts");
      const res = await handleTextReceiver(
        new Request("http://edge.test/text-receiver", { method: "POST", body: JSON.stringify({ family_id: FAMILY, ...body }) }),
        { authenticated: true, isServiceRole: o.service === true, userId: "userId" in o ? o.userId : "anna" },
      );
      return { status: res.status, body: await res.json() };
    }, (_, init) => {
      texts.push(new URLSearchParams(String(init.body)));
      return o.twilio?.clone() ?? Response.json({ sid: "x" }, { status: 201 });
    })
  );
  return { ...result, calls, texts };
}
const mom = { name: "Mom", phone: "(500) 555-0010", checkin_time: "09:00", timezone: "America/Chicago" };

Deno.test("the owner's request sends one consent text, and keeps its wording", async () => {
  const r = await call(mom);
  assertEquals([r.status, r.body], [200, { success: true, consent_id: CONSENT, status: "pending" }]);
  assertEquals(r.calls.find((c) => c.target === "rpc/request_text_receiver")!.body, {
    p_family_id: FAMILY, p_owner_id: "anna", p_phone: "+15005550010", p_name: "Mom", p_checkin_time: "09:00", p_timezone: "America/Chicago",
  });
  assertEquals(r.texts.map((t) => t.get("To")), ["+15005550010"]);
  assertStringIncludes(r.texts[0].get("Body")!, "Anna would like to check on you by text every day around 9:00 AM");
  assertEquals(r.calls.find((c) => c.method === "PATCH")!.body, { consent_text: r.texts[0].get("Body") });
});

Deno.test("nobody but the owner, for any action", async () => {
  for (const action of [undefined, "create", "list", "cancel", "use_app"]) {
    for (const [userId, status] of [["ben", 403], [undefined, 401]] as const) {
      const r = await call({ ...mom, action, consent_id: CONSENT }, { userId });
      assertEquals([r.status, r.texts.length, r.calls.filter((c) => c.target !== "families")], [status, 0, []]);
    }
  }
});

Deno.test("a full plan, a STOP and the rest are refused with a reason and no text", async () => {
  const expected = {
    limit_reached: 403, solo_family: 403, subscription_inactive: 403, already_member: 409, opted_out: 409, declined: 409, too_soon: 429,
  };
  for (const [reason, status] of Object.entries(expected)) {
    const r = await call(mom, { rpc: { status: 200, body: { status: reason } } });
    assertEquals([r.status, r.body.reason, r.texts.length], [status, reason, 0]);
  }
});

Deno.test("bad input is refused before anything is asked", async () => {
  for (const bad of [{ phone: "12" }, { phone: undefined }, { name: "" }, { checkin_time: "25:00" }, { timezone: "Mars/One" }, { family_id: "x" }, { action: "x" }]) {
    const r = await call({ ...mom, ...bad });
    assertEquals([r.status, r.texts.length, r.calls.filter((c) => c.target.startsWith("rpc/"))], [400, 0, []], JSON.stringify(bad));
  }
});

Deno.test("a consent text that did not go out does not count as asked", async () => {
  const later = await call(mom, { twilio: Response.json({ message: "internal" }, { status: 500 }) });
  assertEquals([later.status, later.calls.find((c) => c.method === "PATCH")!.body], [503, { consent_sent_at: null }]);
  const never = await call(mom, { twilio: Response.json({ code: 21211, message: "invalid" }, { status: 400 }) });
  assertEquals([never.status, never.calls.find((c) => c.method === "PATCH")!.body], [422, { consent_sent_at: null, status: "ended" }]);
});

Deno.test("list, cancel and use_app stay inside the owner's family", async () => {
  const consents = [{ id: CONSENT, user_id: "mom", status: "pending" }];
  assertEquals((await call({ action: "list" }, { consents })).body.text_receivers, consents);
  for (const action of ["list", "cancel", "use_app"]) {
    const r = await call({ action, consent_id: CONSENT }, { consents, rpc: { status: 200, body: true } });
    assertEquals([action, r.status], [action, 200]);
    assertEquals(r.calls.find((c) => c.target === "sms_consents")!.query.get("family_id"), `eq.${FAMILY}`);
  }
  assertEquals((await call({ action: "cancel", consent_id: CONSENT })).status, 404);
  assertEquals((await call({ action: "use_app", consent_id: CONSENT })).status, 404);
});

Deno.test("an owner who could not be told about a STOP is told by the retry job", async () => {
  const notice = { consent_id: CONSENT, family_id: FAMILY, owner_id: "anna", owner_name: "Anna", name: "Mom", user_id: "mom", sms_enabled: true };
  const rpc = { status: 200, body: [notice] };
  const retry = { action: "retry_stop_notices", family_id: undefined };
  const r = await call(retry, { userId: undefined, service: true, rpc });
  assertEquals([r.status, r.body.notices], [200, 1]);
  assertEquals(r.calls.find((c) => c.target.startsWith("rpc/"))!.body, { p_phone: null, p_status: "stopped" });
  const other = await call(retry, { rpc });
  assertEquals([other.status, other.calls.filter((c) => c.target.startsWith("rpc/"))], [400, []], "not for an owner to call");
  const create = await call(mom, { userId: undefined, service: true });
  assertEquals([create.status, create.texts.length], [401, 0], "and the job can do nothing else");
  // The owner has no phone on file here, so it stays due.
  assertEquals(r.calls.filter((c) => c.target === "sms_consents"), []);
});
