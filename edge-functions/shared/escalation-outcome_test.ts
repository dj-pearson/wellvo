import { assertEquals } from "std/assert/mod.ts";
import { buildPromptLogRow, decideStep, ownerWasReached, planResend } from "./escalation-outcome.ts";
import type { PriorRow, StepResult } from "./escalation-outcome.ts";
import { fanOutAlert } from "./alert-fanout.ts";
import type { AlertDeps, AlertRecipient } from "./alert-fanout.ts";

const OWNER: AlertRecipient = { userId: "owner", role: "owner" };
const viewer = (n: number): AlertRecipient => ({ userId: `viewer-${n}`, role: "viewer" });
const row = (user_id: string, type: string, status: string): PriorRow => ({ id: `${user_id}-row`, user_id, type, status });

Deno.test("the first attempt sends to everyone and updates no row", () => {
  const plan = planResend([viewer(1), viewer(2)], []);
  assertEquals(plan, { toSend: [viewer(1), viewer(2)], alreadyReached: 0, existingRowIds: new Map(), alreadyEmailed: new Set() });
});

Deno.test("a resend goes only to people not reached, and reuses their row", () => {
  const plan = planResend([viewer(1), viewer(2), viewer(3)], [
    row("viewer-1", "viewer_alert", "sent"),
    row("viewer-2", "viewer_alert", "failed"),
    row("viewer-3", "viewer_alert", "delivered"),
  ]);
  assertEquals(plan.toSend, [viewer(2)]);
  assertEquals(plan.alreadyReached, 2);
  assertEquals(plan.existingRowIds, new Map([["viewer-2", "viewer-2-row"]]));
});

Deno.test("someone told by email alone is tried again on their phone, not by email", () => {
  const emailed = { ...row("owner", "owner_alert", "sent"), error_message: "by email only; push failed" };
  const plan = planResend([OWNER], [emailed]);
  assertEquals([plan.toSend, plan.alreadyReached, [...plan.alreadyEmailed]], [[OWNER], 0, ["owner"]]);
  assertEquals(plan.existingRowIds.get("owner"), "owner-row");
  assertEquals(ownerWasReached([emailed]), true);
  // The phone has confirmed it since.
  assertEquals(planResend([OWNER], [{ ...emailed, status: "delivered" }]).alreadyReached, 1);
});

Deno.test("another kind of alert to the same person does not count", () => {
  const plan = planResend([OWNER], [row("owner", "viewer_alert", "sent")]);
  assertEquals(plan.toSend, [OWNER]);
  assertEquals(plan.existingRowIds.size, 0);
});

Deno.test("the owner was reached when their row says anything but failed", () => {
  assertEquals(ownerWasReached([]), false);
  assertEquals(ownerWasReached([row("owner", "owner_alert", "failed"), row("v", "viewer_alert", "sent")]), false);
  assertEquals(ownerWasReached([row("owner", "owner_alert", "sent")]), true);
  assertEquals(ownerWasReached([row("owner", "owner_alert", "delivered")]), true);
});

const step = (over: Partial<StepResult>): StepResult => ({
  role: "owner",
  recipients: 1,
  reached: 0,
  unreachedRetryable: false,
  settingsFailed: false,
  ownerReached: false,
  ...over,
});
const nothing = { resend: false, bringForwardViewers: false, nobodyReached: false };

Deno.test("step 1: a transient failure is resent; it never moves the clock or reports", () => {
  assertEquals(decideStep(step({ role: "receiver" })), nothing);
  assertEquals(decideStep(step({ role: "receiver", unreachedRetryable: true })), { ...nothing, resend: true });
  assertEquals(decideStep(step({ role: "receiver", reached: 1 })), nothing);
});

Deno.test("step 2: an owner nobody reached brings the viewers forward, resent or not", () => {
  assertEquals(decideStep(step({})), { ...nothing, bringForwardViewers: true });
  assertEquals(decideStep(step({ unreachedRetryable: true })), { ...nothing, resend: true, bringForwardViewers: true });
  assertEquals(decideStep(step({ settingsFailed: true })), { ...nothing, resend: true, bringForwardViewers: true });
  assertEquals(decideStep(step({ reached: 1, settingsFailed: true })), nothing);
});

Deno.test("an email alone moves nothing slower, and is not nobody", () => {
  const emailed = { reached: 1, emailedOnly: 1 };
  assertEquals(decideStep(step(emailed)), { ...nothing, bringForwardViewers: true });
  assertEquals(decideStep(step({ ...emailed, unreachedRetryable: true })), { ...nothing, resend: true, bringForwardViewers: true });
  assertEquals(decideStep(step({ ...emailed, role: "viewer" })), nothing);
});

Deno.test("step 3: nobody reached is reported only when the owner was not either", () => {
  const viewers = { role: "viewer" as const, recipients: 2 };
  assertEquals(decideStep(step(viewers)), { ...nothing, nobodyReached: true });
  assertEquals(decideStep(step({ ...viewers, ownerReached: true })), nothing);
  assertEquals(decideStep(step({ ...viewers, reached: 1 })), nothing);
  assertEquals(decideStep(step({ role: "viewer", recipients: 0 })), { ...nothing, nobodyReached: true });
});

Deno.test("step 3: one viewer who may be reachable is resent although the other was told", () => {
  const viewers = { role: "viewer" as const, recipients: 2, reached: 1 };
  assertEquals(decideStep(step({ ...viewers, unreachedRetryable: true })).resend, true);
  assertEquals(decideStep(step({ ...viewers, reached: 2, settingsFailed: true })).resend, false);
});

Deno.test("only people nobody reached make a step worth resending", async () => {
  const deps = (pushWorks: boolean, smsWorks: boolean): AlertDeps => ({
    getPushTokens: () => Promise.resolve([{ token: "t", platform: "ios" }]),
    sendPush: () => Promise.resolve({ success: pushWorks, statusCode: pushWorks ? 200 : 500 }),
    deactivateToken: () => Promise.resolve(),
    getPhone: () => Promise.resolve("phone"),
    sendSMS: () => Promise.resolve({ success: smsWorks }),
    writeLog: () => Promise.resolve(),
  });
  const viaSms = await fanOutAlert([OWNER], deps(false, true), { sms: true });
  assertEquals([viaSms.retryable, viaSms.unreachedRetryable], [true, false]);
  const neither = await fanOutAlert([OWNER], deps(false, false), { sms: true });
  assertEquals([neither.retryable, neither.unreachedRetryable], [true, true]);
});

Deno.test("a prompt's row has the outcome, the reason and a retry time", () => {
  const now = Date.parse("2026-01-01T09:00:00Z");
  const base = {
    user_id: "receiver",
    checkin_request_id: "request",
    type: "checkin_reminder" as const,
    next_retry_at: "2026-01-01T09:02:00.000Z",
    max_retries: 3,
  };
  assertEquals(buildPromptLogRow("receiver", "request", null, now), { ...base, status: "sent", error_message: null });
  assertEquals(
    buildPromptLogRow("receiver", "request", { reason: "no active push tokens", retryable: false }, now),
    { ...base, status: "failed", error_message: "no active push tokens" },
  );
  assertEquals(buildPromptLogRow("receiver", null, null, now).next_retry_at, null);
});
