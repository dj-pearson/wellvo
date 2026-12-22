import { assertEquals } from "std/assert/mod.ts";

// TOP-002. The dispatch outbox takes a 2xx as "the family was told" and never
// resends it, so a step that could not read who to tell must not answer 2xx.

// CI runs `deno test` with no permissions, and shared/* reads its config on
// import. Answer from here, then load the handler.
const env: Record<string, string> = {
  SUPABASE_URL: "http://db.test",
  SUPABASE_SERVICE_ROLE_KEY: "test-key",
  TWILIO_ACCOUNT_SID: "test",
  TWILIO_AUTH_TOKEN: "test",
  TWILIO_FROM_NUMBER: "+15005550006",
};

type Reply = { status: number; body: unknown };
const ok = (body: unknown): Reply => ({ status: 200, body });
const down: Reply = { status: 503, body: { message: "starting up" } };
const noRow: Reply = { status: 406, body: { code: "PGRST116", message: "0 rows" } };

const healthy: Record<string, Reply> = {
  checkin_requests: ok({ status: "pending" }),
  push_tokens: ok([]),
  users: ok({ display_name: "Test", phone: "+15005550010" }),
  family_members: ok({ id: "member" }),
  receiver_settings: ok({ sms_escalation_enabled: true }),
  notification_log: ok([]),
  unreached_requests: ok([]),
};

type Replies = (table: string, url: URL) => Reply | undefined;
let replies: Replies = () => undefined;
let texts = 0;
let smsWorks = true;
/** Twilio's error body while smsWorks is false. */
let smsError: Record<string, unknown> = { message: "unreachable" };
let errors: string[] = [];
/** Every write, in order; answered with writeReply when it returns something. */
interface Write { method: string; table: string; query: Record<string, string>; body: Record<string, unknown> }
let writes: Write[] = [];
let writeReply: (w: Write) => Reply | undefined = () => undefined;
const written = (table: string) => writes.filter((w) => w.table === table);

// One stub for every test: supabase-js keeps the fetch it was created with.
const fakeFetch: typeof fetch = (input, init) => {
  const url = new URL(input instanceof Request ? input.url : String(input));
  if (url.host === "api.twilio.com") {
    if (!smsWorks) return Promise.resolve(Response.json(smsError, { status: 400 }));
    texts++;
    return Promise.resolve(Response.json({ sid: "x" }, { status: 201 }));
  }
  if (url.host !== "db.test") throw new Error(`unexpected request to ${url.host}`);
  const { method, headers } = init as { method?: string; headers?: HeadersInit };
  const table = url.pathname.split("/").pop()!;
  if (method === "POST" || method === "PATCH") {
    const write = {
      method,
      table,
      query: Object.fromEntries(url.searchParams),
      body: JSON.parse(String((init as { body?: unknown }).body)),
    };
    writes.push(write);
    const reply = writeReply(write);
    return Promise.resolve(reply ? Response.json(reply.body, { status: reply.status }) : new Response(null, { status: 201 }));
  }
  const { status, body } = replies(table, url) ?? healthy[table];
  // PostgREST sends a list unless asked for a single object.
  const single = new Headers(headers).get("Accept")?.includes("vnd.pgrst.object");
  const asList = status === 200 && !single && !Array.isArray(body);
  return Promise.resolve(Response.json(asList ? [body] : body, { status }));
};

/** Runs one step against a fake database; returns the status and texts sent. */
async function run(step: number, fakeReplies: Replies) {
  const realGet = Deno.env.get;
  const realFetch = globalThis.fetch;
  replies = fakeReplies;
  texts = 0;
  errors = [];
  writes = [];
  const realError = console.error;
  console.error = (line: string) => errors.push(JSON.parse(line).message);
  Deno.env.get = (name) => env[name];
  globalThis.fetch = fakeFetch;
  try {
    const { handleEscalationTick } = await import("./index.ts");
    const res = await handleEscalationTick(
      new Request("http://edge.test/escalation-tick", {
        method: "POST",
        body: JSON.stringify({
          request_id: "request",
          receiver_id: "receiver",
          family_id: "family",
          owner_id: "owner",
          escalation_step: step,
        }),
      }),
      { authenticated: true, isServiceRole: true },
    );
    await res.body?.cancel();
    return { status: res.status, texts };
  } finally {
    console.error = realError;
    Deno.env.get = realGet;
    globalThis.fetch = realFetch;
  }
}

/** The viewer list and the receiver's member row both come from family_members. */
const viewers = (ids: string[]) => (table: string, url: URL) =>
  table === "family_members" && url.searchParams.get("role") === "eq.viewer"
    ? ok(ids.map((user_id) => ({ user_id })))
    : undefined;

for (const step of [1, 2, 3]) {
  Deno.test(`step ${step} asks for a resend when the database is down`, async () => {
    assertEquals(await run(step, () => down), { status: 503, texts: 0 });
  });
}

Deno.test("step 2 is done once the owner was texted, even if the push lookup failed", async () => {
  const result = await run(2, (t) => t === "push_tokens" ? down : undefined);
  assertEquals(result, { status: 200, texts: 1 });
});

Deno.test("step 2 asks for a resend when the SMS setting could not be read", async () => {
  const result = await run(2, (t) => t === "receiver_settings" ? down : undefined);
  assertEquals(result, { status: 503, texts: 0 });
});

Deno.test("step 3 alerts the other viewers, then asks for a resend for the unread one", async () => {
  const list = viewers(["viewer-1", "viewer-2"]);
  const result = await run(3, (t, url) =>
    list(t, url) ??
      (t === "users" && url.searchParams.get("id") === "eq.viewer-1" ? down : undefined));
  assertEquals(result, { status: 503, texts: 1 });
});

Deno.test("having nobody to tell is a final answer, not a failed lookup", async () => {
  assertEquals(await run(1, () => undefined), { status: 200, texts: 0 });
  assertEquals(await run(2, (t) => t === "family_members" ? noRow : undefined), { status: 200, texts: 0 });
  assertEquals(await run(3, viewers([])), { status: 200, texts: 0 });
});

Deno.test("healthy steps answer 200 and alert", async () => {
  assertEquals(await run(2, () => undefined), { status: 200, texts: 1 });
  assertEquals(await run(3, viewers(["viewer-1", "viewer-2"])), { status: 200, texts: 2 });
});

// TOP-006: who was reached decides what happens next.

const UNREACHED = "Missed check-in: nobody in the family could be alerted";
const noSms = (t: string) => t === "receiver_settings" ? ok({ sms_escalation_enabled: false }) : undefined;
const priorRows = (...rows: [user: string, type: string, status: string][]) =>
  ok(rows.map(([user_id, type, status]) => ({ id: `${user_id}-row`, user_id, type, status })));

Deno.test("step 1 with no push token logs one failed row with the reason", async () => {
  assertEquals((await run(1, () => undefined)).status, 200);
  assertEquals(writes.map((w) => [w.table, w.body]), [["notification_log", {
    user_id: "receiver",
    checkin_request_id: "request",
    type: "escalation",
    status: "failed",
    error_message: "no active push tokens",
  }]]);
});

Deno.test("an owner nobody can reach brings the viewer step forward, guarded", async () => {
  assertEquals((await run(2, noSms)).status, 200);
  assertEquals(written("notification_log").map((w) => [w.body.type, w.body.status]), [["owner_alert", "failed"]]);
  const [update] = written("checkin_requests");
  assertEquals(update.method, "PATCH");
  assertEquals(Object.keys(update.body), ["next_escalation_at"]);
  assertEquals(update.query, {
    id: "eq.request",
    status: "eq.pending",
    escalation_step: "eq.2",
    next_escalation_at: `gt.${update.body.next_escalation_at}`,
  });
  assertEquals(errors, [], "the viewers are still to be told");
});

Deno.test("a failed owner text both brings the viewers forward and asks for a resend", async () => {
  smsWorks = false;
  try {
    assertEquals(await run(2, () => undefined), { status: 503, texts: 0 });
  } finally {
    smsWorks = true;
  }
  assertEquals(written("checkin_requests").length, 1);
  assertEquals("next_retry_at" in written("notification_log")[0].body, false, "the outbox alone resends it");
});

Deno.test("a text that can never arrive is not resent, and the viewers are still told early", async () => {
  smsWorks = false;
  smsError = { code: 21211, message: "The 'To' number +15005550001 is not a valid phone number.", status: 400 };
  try {
    assertEquals(await run(2, () => undefined), { status: 200, texts: 0 });
  } finally {
    smsWorks = true;
    smsError = { message: "unreachable" };
  }
  assertEquals(written("checkin_requests").length, 1);
  assertEquals(written("notification_log")[0].body.status, "failed");
});

Deno.test("an owner who was reached leaves the clock alone", async () => {
  assertEquals(await run(2, () => undefined), { status: 200, texts: 1 });
  assertEquals(written("checkin_requests"), []);
});

Deno.test("a clock that could not be moved is tried again", async () => {
  writeReply = (w) => w.table === "checkin_requests" ? down : undefined;
  try {
    assertEquals((await run(2, noSms)).status, 503);
  } finally {
    writeReply = () => undefined;
  }
});

Deno.test("a resend skips the viewer already told and updates the other's row", async () => {
  const list = viewers(["viewer-1", "viewer-2"]);
  const result = await run(3, (t, url) =>
    t === "notification_log"
      ? priorRows(["owner", "owner_alert", "failed"], ["viewer-1", "viewer_alert", "sent"], ["viewer-2", "viewer_alert", "failed"])
      : list(t, url));
  assertEquals(result, { status: 200, texts: 1 });
  const [log, ...rest] = written("notification_log");
  assertEquals(rest, []);
  assertEquals([log.method, log.query.id, log.body.status], ["PATCH", "eq.viewer-2-row", "sent"]);
  assertEquals(errors, []);
});

Deno.test("each viewer has one row with their own outcome", async () => {
  const list = viewers(["viewer-1", "viewer-2"]);
  await run(3, (t, url) =>
    list(t, url) ??
      (t === "users" && url.searchParams.get("id") === "eq.viewer-1" ? ok({ display_name: "x", phone: null }) : undefined));
  assertEquals(
    written("notification_log").map((w) => [w.body.user_id, w.body.status]).sort(),
    [["viewer-1", "failed"], ["viewer-2", "sent"]],
  );
});

const nobody = (ids: string[], ownerStatus = "failed") => (t: string, url: URL) =>
  t === "notification_log" ? priorRows(["owner", "owner_alert", ownerStatus]) : noSms(t) ?? viewers(ids)(t, url);

Deno.test("nobody reached is reported once per request", async () => {
  for (const ids of [["viewer-1", "viewer-2"], []]) {
    await run(3, nobody(ids));
    assertEquals(errors, [UNREACHED]);
    assertEquals(written("unreached_requests").map((w) => w.body), [{ checkin_request_id: "request" }]);
  }
  await run(3, nobody(["viewer-1"], "sent"));
  assertEquals(errors, [], "the owner knows");

  writeReply = (w) => w.table === "unreached_requests" ? { status: 409, body: { code: "23505" } } : undefined;
  try {
    await run(3, nobody(["viewer-1"]));
    assertEquals(errors, [], "already reported");
    // The edge function can be deployed before migration 00057.
    writeReply = (w) => w.table === "unreached_requests" ? { status: 404, body: { code: "42P01" } } : undefined;
    await run(3, nobody(["viewer-1"]));
    assertEquals(errors, [UNREACHED], "no table yet: report anyway");
  } finally {
    writeReply = () => undefined;
  }
});

Deno.test("earlier outcomes that cannot be read do not stop the alert", async () => {
  const list = viewers(["viewer-1"]);
  const result = await run(3, (t, url) => t === "notification_log" ? down : list(t, url));
  assertEquals(result, { status: 200, texts: 1 });
});

// TOP-026. The request goes with the account, while the alert is already on its way.
Deno.test("nobody is alerted about someone whose account is gone", async () => {
  const list = viewers(["viewer-1"]);
  for (const step of [1, 2, 3]) {
    for (const none of [ok([]), noRow]) {
      const result = await run(step, (t, url) => t === "checkin_requests" || t === "users" ? none : list(t, url));
      assertEquals(result, { status: 200, texts: 0 });
      assertEquals(writes, []);
    }
  }
});

Deno.test("a request that could not be read is no reason to stay quiet", async () => {
  assertEquals(await run(2, (t) => t === "checkin_requests" ? down : undefined), { status: 200, texts: 1 });
});

// A former owner's deletion takes others' requests along until migration 00069 runs.
Deno.test("a request that vanished does not silence the alert while the person is still here", async () => {
  const gone = (t: string) => t === "checkin_requests" ? noRow : undefined;
  assertEquals(await run(2, gone), { status: 200, texts: 1 });
});
