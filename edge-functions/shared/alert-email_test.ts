import { assert, assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import { withFakeDb } from "./fake-db_fixture.ts";
import { EMAIL_ENV, fakeEmail, quietly } from "./email_fixture.ts";
import { verifyLink } from "./email-links.ts";
import type { AlertEmail } from "./alert-email.ts";

const ALERT: AlertEmail = {
  kind: "missed_checkin",
  title: "Missed Check-In",
  text: "Rae hasn't checked in yet.",
  receiverName: "Rae",
  checkinRequestId: "request",
};

function send(mail: ReturnType<typeof fakeEmail>, alert = ALERT, env: Record<string, string> = EMAIL_ENV) {
  return quietly(() =>
    withFakeDb(
      env,
      (call) => mail.db(call) ?? { status: 500, body: null },
      async () => await (await import("./alert-email.ts")).sendAlertEmail({ userId: "owner", role: "owner" }, alert),
      mail.http,
    )
  );
}
const RESEND_DOWN = () => Response.json({ name: "service_unavailable", message: "down" }, { status: 503 });

Deno.test("an email goes to the confirmed address, with working links and one row", async () => {
  const mail = fakeEmail();
  const { result, calls } = await send(mail);
  assertEquals(result?.success, true);
  assertEquals(calls[0].body, { p_user_id: "owner", p_category: "safety_alerts" });

  const [{ key, authorization, body }] = mail.requests;
  assertEquals([key, authorization], ["missed_checkin/request/owner/owner", "Bearer test"]);
  assertEquals([body.from, body.to, body.subject], [EMAIL_ENV.EMAIL_FROM, ["owner@example.test"], "Missed Check-In: Rae"]);

  const ack = new URL(body.text.match(/https:\S+acknowledge\S+/)[0]);
  assertStringIncludes(body.html, `href="${ack}"`);
  assertEquals(ack.origin, "https://edge.test");
  const at = Date.parse("2026-01-01T00:00:00Z");
  assertEquals(await verifyLink(EMAIL_ENV.EMAIL_LINK_SECRET, ack.searchParams.get("token")!, "acknowledge", at), {
    status: "ok",
    link: { action: "acknowledge", id: "event-1", expiresAt: at + 24 * 60 * 60_000 },
  });

  const unsubscribe = body.headers["List-Unsubscribe"].slice(1, -1);
  assertEquals(body.headers["List-Unsubscribe-Post"], "List-Unsubscribe=One-Click");
  assertStringIncludes(body.text, unsubscribe);
  const verified = await verifyLink(
    EMAIL_ENV.EMAIL_LINK_SECRET,
    new URL(unsubscribe).searchParams.get("token")!,
    "unsubscribe",
    at,
  );
  assert(verified.status === "ok" && verified.link.action === "unsubscribe");
  assertEquals([verified.link.id, verified.link.category], ["owner", "safety_alerts"]);

  const [event] = mail.events;
  assertEquals(
    [event.status, event.provider_message_id, event.checkin_request_id, event.category, event.kind],
    ["sent", "message", "request", "safety_alerts", "missed_checkin"],
  );
  assertEquals(JSON.stringify(event).includes("@"), false, "the address is not stored");
});

Deno.test("a retry does not send an accepted email again", async () => {
  const mail = fakeEmail();
  await send(mail);
  assertEquals((await send(mail)).result, { success: true });
  assertEquals([mail.requests.length, mail.events.length], [1, 1]);
});

Deno.test("a retry of an email that failed is the same email, byte for byte", async () => {
  const mail = fakeEmail();
  mail.provider = RESEND_DOWN;
  const { result } = await send(mail);
  assertEquals([result?.success, result?.final], [false, false]);
  assertStringIncludes(String(result?.reason), "HTTP 503");
  assertEquals(mail.events[0].status, "failed");

  // The provider takes a repeat with the same key and body as one email, so an
  // answer that was lost does not mean a second one.
  mail.provider = () => Response.json({ id: "message" });
  assertEquals((await send(mail)).result?.success, true);
  assertEquals(mail.requests[1], mail.requests[0]);
  assertEquals([mail.events.length, mail.events[0].status, mail.events[0].error_message], [1, "sent", null]);
});

Deno.test("only what is wrong with this email is final", async () => {
  const cases: [number, string, string, boolean][] = [
    [422, "validation_error", "Invalid `to` field", true],
    [409, "invalid_idempotent_request", "x", true],
    [409, "concurrent_idempotent_requests", "x", false],
    [400, "validation_error", "API key is invalid", false],
    [403, "validation_error", "The example.test domain is not verified", false],
    [429, "daily_quota_exceeded", "x", false],
  ];
  for (const [status, name, message, final] of cases) {
    const mail = fakeEmail();
    mail.provider = () => Response.json({ name, message }, { status });
    assertEquals((await send(mail)).result?.final, final, name);
  }
});

Deno.test("no email, no failure: not configured, not migrated, not wanted", async () => {
  for (const name of ["RESEND_API_KEY", "EMAIL_FROM", "EMAIL_LINK_SECRET"]) {
    const { result, calls } = await send(fakeEmail(), ALERT, { ...EMAIL_ENV, [name]: " " });
    assertEquals([result, calls.length], [null, 0], name);
  }
  const before = fakeEmail();
  before.lookup = { status: 404, body: { code: "PGRST202", message: "no function" } };
  assertEquals((await send(before)).result, null);
  const optedOut = fakeEmail();
  optedOut.addresses = {};
  assertEquals((await send(optedOut)).result, null);
  assertEquals([before.requests, optedOut.requests, optedOut.events], [[], [], []]);
});

Deno.test("an address that could not be read is worth another try", async () => {
  const mail = fakeEmail();
  mail.lookup = { status: 503, body: { message: "starting up" } };
  const { result } = await send(mail);
  assertEquals([result?.success, result?.final, mail.requests.length], [false, undefined, 0]);
});

Deno.test("an email that cannot be recorded still goes out, without the button", async () => {
  const mail = fakeEmail();
  mail.insert = { status: 503, body: { message: "starting up" } };
  assertEquals((await send(mail)).result?.success, true);
  assertEquals(mail.requests[0].body.text.includes("/email/acknowledge"), false);
  assertStringIncludes(mail.requests[0].body.text, "/email/unsubscribe");
});

Deno.test("names are escaped in the HTML, and left alone in the text", async () => {
  const mail = fakeEmail();
  const name = `<img src=x onerror="a()"> & 'Rae'`;
  await send(mail, { ...ALERT, receiverName: name, text: `${name} hasn't checked in yet.` });
  const { html, text } = mail.requests[0].body;
  assertEquals(html.includes("<img"), false);
  // In the title, the message and the advice.
  assertEquals(html.split("&lt;img src=x onerror=&quot;a()&quot;&gt; &amp; &#39;Rae&#39;").length - 1, 3);
  assertStringIncludes(text, name);
});
