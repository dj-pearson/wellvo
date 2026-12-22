import { assertEquals } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import { EMAIL_ENV, fakeEmail, quietly } from "../../shared/email_fixture.ts";

// TOP-012. "I need help" with an email leg.

const RECEIVER = "11111111-1111-4111-8111-111111111111";
const FAMILY = "22222222-2222-4222-8222-222222222222";
const TWILIO = { TWILIO_ACCOUNT_SID: "test", TWILIO_AUTH_TOKEN: "test", TWILIO_FROM_NUMBER: "+15005550006" };

/** `alerts` keeps the alert between taps, so a second tap finds the first. */
async function askForHelp(mail: ReturnType<typeof fakeEmail>, phone: string | null, alerts: Record<string, unknown>[] = []) {
  const { result, calls } = await quietly(() =>
    withFakeDb(
      { ...EMAIL_ENV, ...TWILIO },
      (call) => {
        const answer = mail.db(call);
        if (answer) return answer;
        const { method, target, query, body } = call;
        if (target === "checkins" && method === "POST") return { status: 201, body: { id: "checkin" } };
        if (target === "alerts") {
          if (method === "POST") {
            alerts.push({ id: `alert-${alerts.length + 1}`, created_at: new Date().toISOString(), ...body as object });
          }
          if (method === "PATCH") Object.assign(alerts.find((a) => `eq.${a.id}` === query.get("id"))!, body);
          return { status: 200, body: method === "POST" ? alerts.at(-1) : alerts };
        }
        if (method !== "GET") return { status: 204, body: null };
        const rows: Record<string, unknown> = {
          family_members: query.get("role") === "eq.viewer" ? [] : { id: "member", role: "receiver", status: "active" },
          families: { owner_id: "owner" },
          users: { display_name: "Rae", timezone: "UTC", phone },
          receiver_settings: { sms_escalation_enabled: true },
        };
        return { status: 200, body: rows[target] ?? [] };
      },
      async () => {
        const { handleProcessCheckinResponse } = await import("./index.ts");
        const res = await handleProcessCheckinResponse(
          new Request("http://edge.test/process-checkin-response", {
            method: "POST",
            body: JSON.stringify({ receiver_id: RECEIVER, family_id: FAMILY, source: "app", response_type: "need_help" }),
          }),
          { authenticated: true, isServiceRole: false, userId: RECEIVER },
        );
        return { status: res.status, alerted: (await res.json()).alerted };
      },
      (url, init) => url.host === "api.twilio.com" ? Response.json({ sid: "x" }, { status: 201 }) : mail.http(url, init),
    )
  );
  const row = calls.find((c) => c.target === "notification_log")?.body as Record<string, unknown> | undefined;
  return { ...result, closed: calls.some((c) => c.target === "checkin_requests"), row: row && [row.status, row.error_message] };
}

const EMAIL_ALONE = {
  status: 503,
  alerted: false,
  closed: false,
  row: ["sent", "by email only; no active push tokens; SMS: no phone number on file"],
};

Deno.test("email alone: the family is emailed once, and the receiver is still told to call", async () => {
  const mail = fakeEmail();
  const alerts: Record<string, unknown>[] = [];
  assertEquals(await askForHelp(mail, null, alerts), EMAIL_ALONE);
  assertEquals([mail.requests[0].body.subject, mail.events[0].alert_id], ["Help Requested: Rae", "alert-1"]);
  // What an installed app does with the 503.
  assertEquals(await askForHelp(mail, null, alerts), EMAIL_ALONE);
  assertEquals([mail.requests.length, alerts.length], [1, 1]);
});

Deno.test("a text and an email: reached", async () => {
  const mail = fakeEmail();
  assertEquals(await askForHelp(mail, "+15005550010"), { status: 200, alerted: true, closed: true, row: ["sent", "no active push tokens"] });
  assertEquals(mail.requests.length, 1);
});

Deno.test("an email refused for good is not reported as told", async () => {
  const mail = fakeEmail();
  mail.provider = () => Response.json({ name: "validation_error", message: "Invalid `to` field" }, { status: 422 });
  const { status, alerted, row } = await askForHelp(mail, null);
  assertEquals([status, alerted, row?.[0]], [503, false, "failed"]);
});
