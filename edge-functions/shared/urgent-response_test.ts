import { assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import {
  buildUrgentAlertText,
  buildUrgentSMS,
  pickDuplicateOfRoutine,
  planUrgentAlert,
  runExclusive,
  urgentAlertType,
  urgentOutcome,
} from "./urgent-response.ts";
import type { PriorAlert } from "./urgent-response.ts";

const NOON = new Date("2026-03-12T12:00:00Z");
const at = (seconds: number) => new Date(NOON.getTime() + seconds * 1000);

function prior(overrides: Partial<PriorAlert> = {}): PriorAlert {
  return {
    id: "a1",
    type: "need_help",
    created_at: NOON.toISOString(),
    data: { checkin_id: "c1", occurred_at: NOON.toISOString(), reached: true },
    ...overrides,
  };
}

Deno.test("need_help, call_me and kid sos are urgent; everything else is routine", () => {
  assertEquals(urgentAlertType("need_help", undefined), "need_help");
  assertEquals(urgentAlertType("call_me", null), "call_me");
  assertEquals(urgentAlertType("ok", "sos"), "need_help");
  assertEquals(urgentAlertType("ok", undefined), null);
  assertEquals(urgentAlertType("ok", "picking_me_up"), null);
  assertEquals(urgentAlertType("ok", "can_stay_longer"), null);
});

Deno.test("a routine check-in duplicates any row of the day, preferring the routine one", () => {
  const ok = { id: "ok", response_type: "ok" };
  const help = { id: "help", response_type: "need_help" };
  const sos = { id: "sos", response_type: "ok", kid_response_type: "sos" };
  assertEquals(pickDuplicateOfRoutine([]), null);
  assertEquals(pickDuplicateOfRoutine([ok]), ok);
  assertEquals(pickDuplicateOfRoutine([help]), help);
  assertEquals(pickDuplicateOfRoutine([sos, help, ok]), ok);
});

Deno.test("with no earlier alert, send", () => {
  assertEquals(planUrgentAlert([], "need_help", NOON), { action: "send", prior: null });
});

Deno.test("a repeat within two minutes of an alert that reached someone is skipped", () => {
  assertEquals(planUrgentAlert([prior()], "need_help", at(0)).action, "skip");
  assertEquals(planUrgentAlert([prior()], "need_help", at(120)).action, "skip");
  assertEquals(planUrgentAlert([prior()], "need_help", at(121)).action, "send");
});

Deno.test("asking for something different is not a repeat", () => {
  assertEquals(planUrgentAlert([prior()], "call_me", at(10)).action, "send");
});

Deno.test("an earlier attempt that told nobody, or never finished, does not suppress", () => {
  for (const reached of [false, undefined]) {
    const p = prior({ data: { occurred_at: NOON.toISOString(), reached } });
    assertEquals(planUrgentAlert([p], "need_help", at(30)), { action: "resend", prior: p });
  }
});

Deno.test("one successful attempt among several failures is enough to skip", () => {
  const failed = prior({ id: "a2", data: { occurred_at: at(20).toISOString(), reached: false } });
  assertEquals(planUrgentAlert([failed, prior()], "need_help", at(30)).prior?.id, "a1");
});

Deno.test("an offline replay is matched on when it was made, not when it arrived", () => {
  // Made at noon, delivered three hours later; the client then replays it.
  const late = prior({ created_at: at(3 * 3600).toISOString() });
  assertEquals(planUrgentAlert([late], "need_help", NOON).action, "skip");
  // A new request made just after that late delivery is a new request.
  assertEquals(planUrgentAlert([late], "need_help", at(3 * 3600 + 30)).action, "send");
});

Deno.test("an alert with no recorded time or payload falls back to created_at", () => {
  assertEquals(planUrgentAlert([prior({ data: null })], "need_help", at(30)).action, "resend");
  assertEquals(planUrgentAlert([prior({ data: null })], "need_help", at(300)).action, "send");
});

Deno.test("alert text names the request, and says when a late one was sent", () => {
  assertEquals(buildUrgentAlertText("need_help", "Rose", null).title, "Help Requested");
  assertEquals(buildUrgentAlertText("call_me", "Rose", null).title, "Call Requested");
  const late = buildUrgentAlertText("need_help", "Rose", "Tue, Mar 10, 9:03 AM").message;
  assertStringIncludes(late, "Rose");
  assertStringIncludes(late, "Tue, Mar 10, 9:03 AM");
  const sms = buildUrgentSMS(late);
  assertStringIncludes(sms, late);
  assertStringIncludes(sms, "Reply STOP");
});

Deno.test("runExclusive runs same-key calls in turn, even after a failure", async () => {
  const events: string[] = [];
  const step = (name: string, fail = false) => async () => {
    events.push(`${name} start`);
    await new Promise((r) => setTimeout(r, 5));
    events.push(`${name} end`);
    if (fail) throw new Error(name);
    return name;
  };
  const results = await Promise.allSettled([
    runExclusive("k", step("a", true)),
    runExclusive("k", step("b")),
  ]);
  assertEquals(events, ["a start", "a end", "b start", "b end"]);
  assertEquals(results.map((r) => r.status), ["rejected", "fulfilled"]);
});

Deno.test("runExclusive does not make different keys wait", async () => {
  const events: string[] = [];
  let release = () => {};
  const blocked = runExclusive("x", () => new Promise<void>((r) => (release = r)));
  await runExclusive("y", () => {
    events.push("y");
    return Promise.resolve();
  });
  assertEquals(events, ["y"]);
  release();
  await blocked;
});

Deno.test("runExclusive stops waiting for an attempt that never finishes", async () => {
  let release = () => {};
  const stuck = runExclusive("z", () => new Promise<void>((r) => (release = r)));
  assertEquals(await runExclusive("z", () => Promise.resolve("sent"), 10), "sent");
  release();
  await stuck;
});

Deno.test("the receiver is only told it worked when someone was reached", () => {
  const facts = { reached: 0, retryable: false, recipientsUnknown: false };
  assertEquals(urgentOutcome({ ...facts, reached: 1, retryable: true }), "reached");
  assertEquals(urgentOutcome({ ...facts, retryable: true }), "retry");
  assertEquals(urgentOutcome(facts), "nobody");
  // A viewer has it, but the owner could not even be looked up.
  assertEquals(urgentOutcome({ ...facts, reached: 1, recipientsUnknown: true }), "retry");
});

Deno.test("an email alone does not tell someone asking for help that their family knows", () => {
  const facts = { retryable: false, recipientsUnknown: false };
  assertEquals(urgentOutcome({ ...facts, reached: 1, emailedOnly: 1 }), "retry");
  assertEquals(urgentOutcome({ ...facts, reached: 2, emailedOnly: 1 }), "reached");
});
