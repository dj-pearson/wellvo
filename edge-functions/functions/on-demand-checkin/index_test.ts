import { assertEquals } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Call, Reply } from "../../shared/fake-db_fixture.ts";

// TOP-022. The error bodies are the providers' own:
//   FCM     https://firebase.google.com/docs/cloud-messaging/error-codes
//   APNs    https://developer.apple.com/documentation/usernotifications/handling-notification-responses-from-apns

/** Keys made up for this run. */
async function pem(algorithm: EcKeyGenParams | RsaHashedKeyGenParams): Promise<string> {
  const { privateKey } = await crypto.subtle.generateKey(algorithm, true, ["sign", "verify"]) as CryptoKeyPair;
  const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", privateKey));
  return `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...der))}\n-----END PRIVATE KEY-----`;
}
const env = {
  APNS_KEY_ID: "KEY",
  APNS_TEAM_ID: "TEAM",
  APNS_PRIVATE_KEY: btoa(await pem({ name: "ECDSA", namedCurve: "P-256" })),
  FIREBASE_SERVICE_ACCOUNT_JSON: JSON.stringify({
    project_id: "project",
    client_email: "test@project.test",
    token_uri: "https://oauth2.googleapis.com/token",
    private_key: await pem({
      name: "RSASSA-PKCS1-v1_5",
      modulusLength: 2048,
      publicExponent: new Uint8Array([1, 0, 1]),
      hash: "SHA-256",
    }),
  }),
};

type Push = () => Response;
const accepted: Push = () => Response.json({ name: "projects/project/messages/1" });
const apns = (status: number, reason: string): Push => () => Response.json({ reason }, { status });
const fcm = (code: number, status: string, message: string, details?: unknown[]): Push => () =>
  Response.json({ error: { code, message, status, ...(details ? { details } : {}) } }, { status: code });
const fcmError = (errorCode: string) => ({
  "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError",
  errorCode,
});

const IOS = [{ token: "phone", platform: "ios" }];
const ANDROID = [{ token: "phone", platform: "android" }];

async function run(options: {
  tokens?: { token: string; platform: string }[];
  /** By device token. */
  push?: Record<string, Push>;
  replies?: (call: Call) => Reply | undefined;
  userId?: string;
}) {
  const rows: Record<string, unknown> = {
    families: { owner_id: "owner" },
    family_members: { id: "member", role: "receiver", status: "active" },
    users: { display_name: "Olive" },
    receiver_settings: { grace_period_minutes: 30 },
    checkin_requests: { id: "request" },
    push_tokens: options.tokens ?? IOS,
  };
  const { error, log, info, warn } = console;
  console.error = console.log = console.info = console.warn = () => {};
  try {
    const { result, calls } = await withFakeDb(
      env,
      (call) =>
        options.replies?.(call) ??
          (call.method === "GET" || call.target === "checkin_requests"
            ? { status: 200, body: rows[call.target] }
            : { status: 204, body: null }),
      async () => {
        const { handleOnDemandCheckin } = await import("./index.ts");
        const res = await handleOnDemandCheckin(
          new Request("http://edge.test/on-demand-checkin", {
            method: "POST",
            body: JSON.stringify({ receiver_id: "receiver", family_id: "family" }),
          }),
          { authenticated: true, isServiceRole: false, userId: options.userId ?? "owner" },
        );
        return { status: res.status, body: await res.json() };
      },
      (url, init) => {
        if (url.host === "oauth2.googleapis.com") return Response.json({ access_token: "x", expires_in: 3600 });
        const device = url.host === "fcm.googleapis.com"
          ? JSON.parse(String(init.body)).message.token
          : url.pathname.split("/").pop()!;
        return (options.push?.[device] ?? accepted)();
      },
    );
    return {
      ...result,
      logged: calls.filter((c) => c.target === "notification_log").map((c) => c.body as Record<string, unknown>),
      retired: calls.filter((c) => c.target === "push_tokens" && c.method === "PATCH")
        .map((c) => [c.query.get("token"), c.body]),
    };
  } finally {
    Object.assign(console, { error, log, info, warn });
  }
}

const answer = (device_reached: boolean) => ({ success: true, request_id: "request", device_reached });
const minutesAhead = (iso: unknown) => Math.round((Date.parse(String(iso)) - Date.now()) / 60_000);

Deno.test("an accepted prompt is a sent row, and says a device was reached", async () => {
  for (const tokens of [IOS, ANDROID]) {
    const { status, body, logged, retired } = await run({ tokens });
    assertEquals([status, body], [200, answer(true)]);
    const [{ next_retry_at, ...row }, ...rest] = logged;
    assertEquals(rest, []);
    assertEquals(minutesAhead(next_retry_at), 2);
    assertEquals(row, {
      user_id: "receiver",
      checkin_request_id: "request",
      type: "checkin_reminder",
      status: "sent",
      error_message: null,
      max_retries: 3,
    });
    assertEquals(retired, []);
  }
});

Deno.test("a prompt nobody got keeps success and request_id, and is a failed row due a retry", async () => {
  const lookupDown = (c: Call) => c.target === "push_tokens" ? { status: 503, body: { message: "starting up" } } : undefined;
  const cases: [Parameters<typeof run>[0], string][] = [
    [{ tokens: [] }, "no active push tokens"],
    [{ push: { phone: apns(503, "ServiceUnavailable") } }, "push failed on 1 device(s): ServiceUnavailable"],
    [{ push: { phone: () => { throw new Error("connection reset"); } } }, "push failed on 1 device(s): connection reset"],
    [{ replies: lookupDown }, "push token lookup failed: starting up"],
  ];
  for (const [options, reason] of cases) {
    const { status, body, logged } = await run(options);
    assertEquals([status, body], [200, answer(false)], reason);
    assertEquals(logged.length, 1);
    assertEquals([logged[0].status, logged[0].error_message, logged[0].max_retries], ["failed", reason, 3]);
    assertEquals(minutesAhead(logged[0].next_retry_at), 2);
  }
});

Deno.test("one of two devices is enough, and the dead one is retired", async () => {
  const { body, logged, retired } = await run({
    tokens: [...IOS, { token: "tablet", platform: "android" }],
    push: { phone: apns(410, "Unregistered") },
  });
  assertEquals(body, answer(true));
  assertEquals(logged.map((l) => l.status), ["sent"]);
  assertEquals(retired, [["eq.phone", { is_active: false }]]);
});

Deno.test("a database that cannot record the outcome does not lose the answer", async () => {
  const { status, body } = await run({
    push: { phone: apns(410, "Unregistered") },
    replies: (c) =>
      c.target === "notification_log" || (c.target === "push_tokens" && c.method === "PATCH")
        ? { status: 503, body: { message: "starting up" } }
        : undefined,
  });
  assertEquals([status, body], [200, answer(false)]);
});

// TOP-023. The apps say "their phone" unless told that this is someone who gets texts.
Deno.test("someone who checks in by text is never reported as a phone that was missed", async () => {
  const settings = (reply: Reply) => (c: Call) =>
    c.target === "receiver_settings" && c.query.get("select") === "check_in_channel" ? reply : undefined;
  const asked = (reply: Reply) => run({ tokens: [], replies: settings(reply) });

  const text = await asked({ status: 200, body: [{ check_in_channel: "sms" }] });
  assertEquals([text.status, text.body], [200, { ...answer(false), channel: "sms" }]);
  assertEquals((await asked({ status: 200, body: [{ check_in_channel: "app" }] })).body, answer(false));
  // Before migration 00064, or with the database gone, the answer still arrives.
  for (const reply of [
    { status: 400, body: { code: "42703", message: "column does not exist" } },
    { status: 503, body: { message: "starting up" } },
  ]) {
    const { status, body } = await asked(reply);
    assertEquals([status, body], [200, answer(false)]);
  }
});

Deno.test("only the owner can ask", async () => {
  const { status, logged } = await run({ userId: "someone-else" });
  assertEquals([status, logged], [403, []]);
});

const DEAD: [string, typeof IOS, Push][] = [
  ["FCM UNREGISTERED", ANDROID, fcm(404, "NOT_FOUND", "Requested entity was not found.", [fcmError("UNREGISTERED")])],
  ["APNs BadDeviceToken", IOS, apns(400, "BadDeviceToken")],
  ["APNs DeviceTokenNotForTopic", IOS, apns(400, "DeviceTokenNotForTopic")],
  ["APNs Unregistered", IOS, () => Response.json({ reason: "Unregistered", timestamp: 1700000000000 }, { status: 410 })],
  ["APNs ExpiredToken", IOS, apns(410, "ExpiredToken")],
];
for (const [name, tokens, push] of DEAD) {
  Deno.test(`${name} retires the token`, async () => {
    assertEquals((await run({ tokens, push: { phone: push } })).retired, [["eq.phone", { is_active: false }]]);
  });
}

const badRequest = {
  "@type": "type.googleapis.com/google.rpc.BadRequest",
  fieldViolations: [{ field: "message.data[0].value", description: "Invalid value at 'message.data[0].value' (TYPE_STRING), 12" }],
};
/** The reason is what the log row must name. */
const ALIVE: [string, typeof IOS, Push][] = [
  ["QUOTA_EXCEEDED", ANDROID, fcm(429, "RESOURCE_EXHAUSTED", "Quota exceeded.", [fcmError("QUOTA_EXCEEDED")])],
  ["THIRD_PARTY_AUTH_ERROR", ANDROID, fcm(401, "UNAUTHENTICATED", "Auth error from APNS or Web Push Service", [fcmError("THIRD_PARTY_AUTH_ERROR")])],
  ["UNAUTHENTICATED", ANDROID, fcm(401, "UNAUTHENTICATED", "Request had invalid authentication credentials.")],
  ["SENDER_ID_MISMATCH", ANDROID, fcm(403, "PERMISSION_DENIED", "SenderId mismatch", [fcmError("SENDER_ID_MISMATCH")])],
  ["UNAVAILABLE", ANDROID, fcm(503, "UNAVAILABLE", "The service is currently unavailable.", [fcmError("UNAVAILABLE")])],
  ["INTERNAL", ANDROID, fcm(500, "INTERNAL", "Internal error encountered.", [fcmError("INTERNAL")])],
  // A payload problem gets the same code as a malformed token.
  ["INVALID_ARGUMENT", ANDROID, fcm(400, "INVALID_ARGUMENT", "The registration token is not a valid FCM registration token", [fcmError("INVALID_ARGUMENT")])],
  ["INVALID_ARGUMENT", ANDROID, fcm(400, "INVALID_ARGUMENT", "Invalid value at 'message.data[0].value' (TYPE_STRING), 12", [badRequest])],
  // No FcmError: the project was not found, not the device.
  ["NOT_FOUND", ANDROID, fcm(404, "NOT_FOUND", "Requested entity was not found.")],
  ["Unknown FCM error", ANDROID, () => new Response("<html>502</html>", { status: 502 })],
  ["BadTopic", IOS, apns(400, "BadTopic")],
  ["BadExpirationDate", IOS, apns(400, "BadExpirationDate")],
  ["PayloadEmpty", IOS, apns(400, "PayloadEmpty")],
  ["InvalidProviderToken", IOS, apns(403, "InvalidProviderToken")],
  ["TooManyRequests", IOS, apns(429, "TooManyRequests")],
  ["InternalServerError", IOS, apns(500, "InternalServerError")],
];
Deno.test("quota, auth, server and request errors retire nothing, and are named in the log", async () => {
  for (const [reason, tokens, push] of ALIVE) {
    const { retired, logged } = await run({ tokens, push: { phone: push } });
    assertEquals([retired, logged[0].error_message], [[], `push failed on 1 device(s): ${reason}`]);
  }
});
