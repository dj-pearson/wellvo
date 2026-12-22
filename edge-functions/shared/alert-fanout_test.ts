import { assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import { fanOutAlert, selectAlertRecipients } from "./alert-fanout.ts";
import type { AlertDeps, AlertLogRow, AlertRecipient } from "./alert-fanout.ts";

const OWNER: AlertRecipient = { userId: "owner", role: "owner" };
const VIEWER: AlertRecipient = { userId: "viewer", role: "viewer" };

/** Everything works unless a test overrides it. */
function harness(overrides: Partial<AlertDeps> = {}) {
  const calls = { push: [] as string[], sms: [] as string[], dead: [] as string[], log: [] as AlertLogRow[] };
  const deps: AlertDeps = {
    getPushTokens: (id) => Promise.resolve([{ token: `${id}-phone`, platform: "ios" }]),
    sendPush: (t) => {
      calls.push.push(t.token);
      return Promise.resolve({ success: true, statusCode: 200 });
    },
    deactivateToken: (t) => {
      calls.dead.push(t.token);
      return Promise.resolve();
    },
    getPhone: (id) => Promise.resolve(`phone-of-${id}`),
    sendSMS: (phone) => {
      calls.sms.push(phone);
      return Promise.resolve({ success: true });
    },
    writeLog: (row) => {
      calls.log.push(row);
      return Promise.resolve();
    },
    ...overrides,
  };
  return { deps, calls };
}

Deno.test("recipients are the owner then each viewer once, never the receiver", () => {
  assertEquals(selectAlertRecipients("owner", ["viewer", "VIEWER", "owner", "receiver"], "receiver"), [
    OWNER,
    VIEWER,
  ]);
  assertEquals(selectAlertRecipients(null, ["viewer"], "receiver"), [VIEWER]);
  assertEquals(selectAlertRecipients(undefined, [], "receiver"), []);
});

Deno.test("owner and viewers each get a push and one sent row", async () => {
  const { deps, calls } = harness();
  const result = await fanOutAlert([OWNER, VIEWER], deps, { sms: false });
  assertEquals(calls.push.sort(), ["owner-phone", "viewer-phone"]);
  assertEquals(calls.sms, []);
  assertEquals(result.reached, 2);
  assertEquals(calls.log.length, 2);
  assertEquals(result.rows, [
    { user_id: "owner", checkin_request_id: null, type: "owner_alert", status: "sent", error_message: null },
    { user_id: "viewer", checkin_request_id: null, type: "viewer_alert", status: "sent", error_message: null },
  ]);
});

Deno.test("SMS goes to owner and viewers when the receiver has it on", async () => {
  const { deps, calls } = harness();
  await fanOutAlert([OWNER, VIEWER], deps, { sms: true });
  assertEquals(calls.sms.sort(), ["phone-of-owner", "phone-of-viewer"]);
});

Deno.test("SMS alone counts as sent, and the row still names the push problem", async () => {
  const { deps } = harness({ getPushTokens: () => Promise.resolve([]) });
  const { rows, reached } = await fanOutAlert([OWNER], deps, { sms: true });
  assertEquals(reached, 1);
  assertEquals(rows[0].status, "sent");
  assertEquals(rows[0].error_message, "no active push tokens");
});

Deno.test("no channel working is a failed row that gives every reason", async () => {
  const { deps } = harness({
    getPushTokens: () => Promise.resolve([]),
    sendSMS: () => Promise.resolve({ success: false, reason: "Twilio not configured" }),
  });
  const { rows, reached } = await fanOutAlert([OWNER], deps, { sms: true });
  assertEquals(reached, 0);
  assertEquals(rows[0].status, "failed");
  assertEquals(rows[0].error_message, "no active push tokens; SMS failed: Twilio not configured");
});

Deno.test("no phone number is a reason, not a send", async () => {
  const { deps, calls } = harness({
    getPushTokens: () => Promise.resolve([]),
    getPhone: () => Promise.resolve(null),
  });
  const { rows } = await fanOutAlert([OWNER], deps, { sms: true });
  assertEquals(calls.sms, []);
  assertStringIncludes(rows[0].error_message!, "no phone number on file");
});

Deno.test("one person's failure does not stop the next person's alert", async () => {
  const { deps } = harness({
    getPushTokens: (id) =>
      id === "owner"
        ? Promise.reject(new Error("db down"))
        : Promise.resolve([{ token: "t", platform: "android" }]),
  });
  const { rows, reached } = await fanOutAlert([OWNER, VIEWER], deps, { sms: false });
  assertEquals(rows.map((r) => r.status), ["failed", "sent"]);
  assertEquals(rows[0].error_message, "push token lookup failed: db down");
  assertEquals(reached, 1);
});

Deno.test("a device that throws does not abandon the person's other device", async () => {
  const { deps } = harness({
    getPushTokens: () => Promise.resolve([{ token: "bad", platform: "ios" }, { token: "good", platform: "ios" }]),
    sendPush: (t) =>
      t.token === "bad" ? Promise.reject(new Error("network")) : Promise.resolve({ success: true }),
  });
  assertEquals((await fanOutAlert([OWNER], deps, { sms: false })).rows[0].status, "sent");
});

Deno.test("only tokens the provider calls dead are deactivated", async () => {
  const { deps, calls } = harness({
    getPushTokens: () => Promise.resolve([{ token: "gone", platform: "ios" }, { token: "busy", platform: "ios" }]),
    sendPush: (t) =>
      Promise.resolve(
        t.token === "gone"
          ? { success: false, statusCode: 410, reason: "Unregistered" }
          : { success: false, statusCode: 503, reason: "ServiceUnavailable" },
      ),
  });
  const { rows } = await fanOutAlert([OWNER], deps, { sms: false });
  assertEquals(calls.dead, ["gone"]);
  assertEquals(rows[0].error_message, "push failed on 2 device(s): Unregistered, ServiceUnavailable");
});

Deno.test("a provider that never answers is a failure, not a hang", async () => {
  const { deps } = harness({ sendPush: () => new Promise(() => {}) });
  const { rows } = await fanOutAlert([OWNER], deps, { sms: false, timeoutMs: 10 });
  assertEquals(rows[0].status, "failed");
  assertStringIncludes(rows[0].error_message!, "no response within 10ms");
});

Deno.test("a log write that fails does not change who was reached", async () => {
  const { deps } = harness({ writeLog: () => Promise.reject(new Error("db down")) });
  assertEquals((await fanOutAlert([OWNER], deps, { sms: false })).reached, 1);
});

Deno.test("a failed attempt is retryable; having nothing to try is not", async () => {
  const retryable = async (overrides: Partial<AlertDeps>, sms = false) =>
    (await fanOutAlert([OWNER], harness(overrides).deps, { sms, timeoutMs: 10 })).retryable;
  const noTokens = { getPushTokens: () => Promise.resolve([]) };

  assertEquals(await retryable({}), false);
  assertEquals(await retryable(noTokens), false);
  assertEquals(await retryable({ ...noTokens, getPhone: () => Promise.resolve(null) }, true), false);
  assertEquals(
    await retryable({ sendPush: () => Promise.resolve({ success: false, statusCode: 410 }) }),
    false,
  );

  assertEquals(await retryable({ getPushTokens: () => Promise.reject(new Error("db down")) }), true);
  assertEquals(
    await retryable({ sendPush: () => Promise.resolve({ success: false, statusCode: 503 }) }),
    true,
  );
  assertEquals(await retryable({ sendPush: () => new Promise(() => {}) }), true);
  assertEquals(await retryable({ ...noTokens, sendSMS: () => Promise.resolve({ success: false }) }, true), true);
  assertEquals(
    await retryable({ ...noTokens, sendSMS: () => Promise.resolve({ success: false, final: true }) }, true),
    false,
  );
  assertEquals(await retryable({ ...noTokens, getPhone: () => Promise.reject(new Error("db down")) }, true), true);
});

// TOP-012: email is a channel only for the people who get it.

const pushOff = { getPushTokens: () => Promise.resolve([]) };

Deno.test("someone who gets no email is judged by the other channels alone", async () => {
  const { deps } = harness({ ...pushOff, sendEmail: () => Promise.resolve(null) });
  const result = await fanOutAlert([OWNER], deps, { sms: false });
  assertEquals(result.rows[0].error_message, "no active push tokens");
  assertEquals([result.reached, result.emailedOnly, result.retryable], [0, 0, false]);
});

Deno.test("an accepted email reaches someone, and is told apart from a phone", async () => {
  const accepted = { sendEmail: () => Promise.resolve({ success: true }) };
  const alone = await fanOutAlert([OWNER], harness({ ...pushOff, ...accepted }).deps, { sms: false });
  assertEquals([alone.reached, alone.emailedOnly], [1, 1]);
  assertEquals([alone.rows[0].status, alone.rows[0].error_message], ["sent", "by email only; no active push tokens"]);

  const both = await fanOutAlert([OWNER], harness(accepted).deps, { sms: false });
  assertEquals([both.reached, both.emailedOnly, both.rows[0].error_message], [1, 0, null]);
});

Deno.test("an email nobody accepted reaches no one", async () => {
  const cases: [AlertDeps["sendEmail"], boolean, boolean, string][] = [
    [() => Promise.resolve({ success: false, reason: "down" }), true, false, "email failed: down"],
    [() => Promise.resolve({ success: false, reason: "bad", final: true }), false, true, "email failed: bad"],
    [() => Promise.reject(new Error("boom")), true, false, "email failed: boom"],
    [() => new Promise(() => {}), true, false, "email failed: no response within 20ms"],
  ];
  for (const [sendEmail, retryable, refused, reason] of cases) {
    const result = await fanOutAlert([OWNER], harness({ ...pushOff, sendEmail }).deps, { sms: false, timeoutMs: 20 });
    assertEquals([result.reached, result.emailedOnly], [0, 0]);
    assertEquals([result.unreachedRetryable, result.emailRefused], [retryable, refused]);
    assertEquals([result.rows[0].status, result.rows[0].error_message], ["failed", `no active push tokens; ${reason}`]);
  }
});
