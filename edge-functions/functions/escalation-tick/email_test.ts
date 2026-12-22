import { assertEquals } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import { EMAIL_ENV, fakeEmail, quietly } from "../../shared/email_fixture.ts";

// TOP-012. The email leg of a missed check-in, for people with no push and no SMS.

type Row = Record<string, unknown>;

/** `log` keeps notification_log between calls, as the outbox's retry would find it. */
function step(n: number, mail: ReturnType<typeof fakeEmail>, log: Row[] = [], env: Record<string, string> = EMAIL_ENV) {
  return quietly(async () => {
    const { result, calls } = await withFakeDb(
      env,
      (call) => {
        const answer = mail.db(call);
        if (answer) return answer;
        const { method, target, query, body } = call;
        if (target === "notification_log") {
          if (method === "POST") log.push({ id: `row-${log.length + 1}`, ...body as Row });
          if (method === "PATCH") Object.assign(log.find((r) => `eq.${r.id}` === query.get("id"))!, body);
          return method === "GET" ? { status: 200, body: log } : { status: 201, body: null };
        }
        if (method !== "GET") return { status: 204, body: null };
        const rows: Record<string, unknown> = {
          checkin_requests: { status: "pending" },
          push_tokens: [],
          users: { display_name: "Rae", phone: null },
          family_members: query.get("role") === "eq.viewer" ? [{ user_id: "viewer-1" }, { user_id: "viewer-2" }] : { id: "m" },
          receiver_settings: { sms_escalation_enabled: false },
        };
        return { status: 200, body: rows[target] ?? [] };
      },
      async () => {
        const { handleEscalationTick } = await import("./index.ts");
        const res = await handleEscalationTick(
          new Request("http://edge.test/escalation-tick", {
            method: "POST",
            body: JSON.stringify({
              request_id: "request",
              receiver_id: "receiver",
              family_id: "family",
              owner_id: "owner",
              escalation_step: n,
            }),
          }),
          { authenticated: true, isServiceRole: true },
        );
        await res.body?.cancel();
        return res.status;
      },
      mail.http,
    );
    const viewersEarly = calls.some((c) => c.target === "checkin_requests" && c.method === "PATCH");
    return { status: result, viewersEarly, log };
  });
}
const outcomes = (log: Row[]) => log.map((r) => [r.user_id, r.type, r.status, r.error_message]);

Deno.test("an owner reached by email alone counts as reached", async () => {
  const mail = fakeEmail();
  const { status, viewersEarly, log } = await step(2, mail);
  assertEquals([status, viewersEarly], [200, false]);
  assertEquals(outcomes(log), [["owner", "owner_alert", "sent", "no active push tokens"]]);
  assertEquals(mail.requests.map((r) => r.body.subject), ["Missed Check-In: Rae"]);
});

Deno.test("an email the provider did not take brings the viewers forward and is retried once it can", async () => {
  const mail = fakeEmail();
  mail.provider = () => Response.json({ name: "service_unavailable", message: "down" }, { status: 503 });
  const first = await step(2, mail);
  assertEquals([first.status, first.viewersEarly, first.log[0].status], [503, true, "failed"]);

  mail.provider = () => Response.json({ id: "message" });
  const second = await step(2, mail, first.log);
  assertEquals([second.status, second.log.length, second.log[0].status], [200, 1, "sent"]);
  assertEquals(mail.requests.length, 2);
});

Deno.test("an email refused for good is not retried", async () => {
  const mail = fakeEmail();
  mail.provider = () => Response.json({ name: "validation_error", message: "Invalid `to` field" }, { status: 422 });
  const { status, viewersEarly, log } = await step(2, mail);
  assertEquals([status, viewersEarly, log[0].status], [200, true, "failed"]);
});

Deno.test("a retry emails only the viewer who did not get it", async () => {
  const mail = fakeEmail();
  mail.addresses = { "viewer-1": "one@example.test", "viewer-2": "two@example.test" };
  let n = 0;
  mail.provider = () => n++ === 0 ? Response.json({ id: "message" }) : Response.json({ message: "down" }, { status: 500 });
  const first = await step(3, mail);
  assertEquals(first.status, 503);

  mail.provider = () => Response.json({ id: "message" });
  assertEquals((await step(3, mail, first.log)).status, 200);
  assertEquals(first.log.map((r) => r.status), ["sent", "sent"]);
  const to = mail.requests.map((r) => r.body.to[0]);
  assertEquals([to.length, new Set(to).size, to[2]], [3, 2, to[1]]);
});

Deno.test("an accepted email is not repeated when its log row was lost", async () => {
  const mail = fakeEmail();
  await step(2, mail);
  assertEquals((await step(2, mail, [])).log[0].status, "sent");
  assertEquals(mail.requests.length, 1);
});

Deno.test("the person who missed the check-in is not emailed", async () => {
  const mail = fakeEmail();
  mail.addresses = { receiver: "receiver@example.test" };
  await step(1, mail);
  assertEquals(mail.requests, []);
});

Deno.test("without email configured, or before migration 00062, nothing changes", async () => {
  const unset = await step(2, fakeEmail(), [], {});
  const mail = fakeEmail();
  mail.lookup = { status: 404, body: { code: "PGRST202", message: "no function" } };
  const before = await step(2, mail);
  for (const { status, viewersEarly, log } of [unset, before]) {
    assertEquals([status, viewersEarly], [200, true]);
    assertEquals(outcomes(log), [["owner", "owner_alert", "failed", "no active push tokens"]]);
  }
});
