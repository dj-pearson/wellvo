import { assert, assertEquals } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Call, Reply } from "../../shared/fake-db_fixture.ts";
import { EMAIL_ENV, fakeEmail, quietly } from "../../shared/email_fixture.ts";

// TOP-026. Who gets a notice, and when it is tried again, is decided in SQL:
// supabase/tests/test_00069_departure_notices.sql.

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
const NOTICE = "11111111-1111-4111-8111-111111111111";
const ok = (body: unknown): Reply => ({ status: 200, body });

/** Keeps the notice between requests, as the table would. */
class World {
  mail = fakeEmail();
  devices = ["phone"];
  notice: Record<string, unknown> | null;
  claim: Reply | null = null;
  apns = () => new Response(null);
  // deno-lint-ignore no-explicit-any
  pushes: { device: string; payload: any; collapse: string | null }[] = [];
  texts: string[] = [];

  constructor(over: Record<string, unknown> = {}) {
    this.notice = {
      status: "send", owner_id: "owner", name: "Mom", role: "receiver", solo: false, sms_enabled: false,
      live_activity_tokens: [], ...over,
    };
  }

  db = (call: Call): Reply => {
    const { target, method, query } = call;
    if (target === "rpc/claim_departure_notice") return this.claim ?? ok(this.notice ?? { status: "gone" });
    if (target === "departure_notices" && method === "DELETE") {
      assertEquals(query.get("id"), `eq.${NOTICE}`);
      this.notice = null;
    }
    if (target === "push_tokens" && method === "GET") return ok(this.devices.map((token) => ({ token, platform: "ios" })));
    if (target === "users") return ok({ phone: "+15005550010" });
    if (target === "sms_opt_outs") return ok([]);
    return this.mail.db(call) ?? { status: 204, body: null };
  };

  http = (url: URL, init: RequestInit): Response => {
    if (url.host === "api.resend.com") return this.mail.http(url, init);
    if (url.host === "api.twilio.com") {
      this.texts.push(new URLSearchParams(String(init.body)).get("Body")!);
      return Response.json({ sid: "x" }, { status: 201 });
    }
    this.pushes.push({
      device: url.pathname.split("/").pop()!,
      payload: JSON.parse(String(init.body)),
      collapse: new Headers(init.headers).get("apns-collapse-id"),
    });
    return this.apns();
  };

  async tell(body: unknown = { notice_id: NOTICE }): Promise<{ status: number; body: Record<string, unknown> }> {
    const { result } = await quietly(() =>
      withFakeDb({ ...ENV, ...EMAIL_ENV }, this.db, async () => {
        const { handleMemberLeft } = await import("./index.ts");
        const res = await handleMemberLeft(
          new Request("http://edge.test/", { method: "POST", body: JSON.stringify(body) }),
          { authenticated: true, isServiceRole: true },
        );
        return { status: res.status, body: await res.json() };
      }, this.http)
    );
    return result;
  }
}

Deno.test("the owner gets a push and an email, once", async () => {
  const w = new World();
  assertEquals(await w.tell(), { status: 200, body: { sent: true, push: "sent", email: "sent", sms: "none" } });
  assertEquals(w.pushes.length, 1);
  const [push] = w.pushes;
  assertEquals(push.payload, {
    aps: {
      alert: {
        title: "Mom has left Daily OK",
        body: "They won't be asked to check in any more, and you won't get alerts about them.",
      },
      sound: "default",
      "interruption-level": "time-sensitive",
    },
    type: "member_left",
  });
  assertEquals(push.collapse, `member-left-${NOTICE}`);
  assertEquals(w.mail.requests.map((r) => [r.key, r.body.subject]), [[`member_left/${NOTICE}`, "Mom has left Daily OK"]]);
  assertEquals(w.mail.events.map((e) => e.category), ["lifecycle"], "owners get these unless they said no");

  assertEquals(await w.tell(), { status: 200, body: { sent: false, reason: "gone" } });
  assertEquals([w.pushes.length, w.mail.requests.length, w.texts.length], [1, 1, 0]);
});

Deno.test("it says no more than that they left", async () => {
  await new World().tell(); // Loads the module inside the fake.
  const { departureText } = await import("./index.ts");
  const people = [
    { name: "Mom", role: "receiver", solo: false },
    { name: "Mom", role: "viewer", solo: false },
    { name: "Mom", role: "viewer", solo: true },
  ] as const;
  const bodies = people.map((p) => {
    const { title, body } = departureText(p);
    assertEquals(title, "Mom has left Daily OK");
    assert(!/delet|account|remov|because|phone|email/i.test(title + body), body);
    return body;
  });
  assertEquals(new Set(bodies).size, 3);
  assertEquals(departureText({ name: " \u0000 ", role: "receiver", solo: false }).title, "A family member has left Daily OK");
});

Deno.test("an owner whose phone could not be reached is told again, without a second email", async () => {
  const w = new World();
  w.apns = () => Response.json({ reason: "InternalServerError" }, { status: 500 });
  assertEquals((await w.tell()).status, 503);
  assert(w.notice, "still due");
  w.apns = () => new Response(null);
  assertEquals((await w.tell()).status, 200);
  assertEquals(w.notice, null);
  assertEquals(w.mail.requests.length, 1);
});

Deno.test("an email is enough for an owner without a phone to push to", async () => {
  const w = new World();
  w.devices = [];
  assertEquals((await w.tell()).body, { sent: true, push: "none", email: "sent", sms: "none" });
  assertEquals(w.notice, null);
});

Deno.test("with nothing that works, it stays due", async () => {
  const w = new World();
  w.devices = [];
  w.mail.addresses = {};
  assertEquals(await w.tell(), {
    status: 503,
    body: { error: "Not delivered yet", push: "none", email: "none", sms: "none" },
  });
  assert(w.notice);
});

Deno.test("a text goes out only when the push did not, and only if texts were on", async () => {
  const w = new World({ sms_enabled: true });
  await w.tell();
  assertEquals(w.texts, []);

  const offline = new World({ sms_enabled: true });
  offline.devices = [];
  assertEquals((await offline.tell()).body.sms, "sent");
  assertEquals(offline.texts, [
    "Daily OK: Mom has left Daily OK. They won't be asked to check in any more, and you won't get alerts about them. " +
    "Reply STOP to opt out.",
  ]);
});

Deno.test("an overdue timer about them comes off the owner's Lock Screen", async () => {
  const w = new World({ live_activity_tokens: ["timer"] });
  assertEquals((await w.tell()).status, 200);
  const timer = w.pushes.find((p) => p.device === "timer");
  assertEquals(timer?.payload.aps.event, "end");
});

Deno.test("nothing is sent while another attempt runs, or when the notice can't be read", async () => {
  const w = new World();
  w.claim = ok({ status: "busy" });
  assertEquals(await w.tell(), { status: 200, body: { sent: false, reason: "busy" } });
  w.claim = { status: 503, body: { message: "starting up" } };
  assertEquals((await w.tell()).status, 503);
  assertEquals((await w.tell({ notice_id: "x" })).status, 400);
  assertEquals((await w.tell(null)).status, 400);
  assertEquals([w.pushes.length, w.mail.requests.length], [0, 0]);
});
