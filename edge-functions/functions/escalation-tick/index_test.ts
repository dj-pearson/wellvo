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
};

type Replies = (table: string, url: URL) => Reply | undefined;
let replies: Replies = () => undefined;
let texts = 0;

// One stub for every test: supabase-js keeps the fetch it was created with.
const fakeFetch: typeof fetch = (input, init) => {
  const url = new URL(input instanceof Request ? input.url : String(input));
  if (url.host === "api.twilio.com") {
    texts++;
    return Promise.resolve(Response.json({ sid: "x" }, { status: 201 }));
  }
  if (url.host !== "db.test") throw new Error(`unexpected request to ${url.host}`);
  const { method, headers } = init as { method?: string; headers?: HeadersInit };
  if (method === "POST") return Promise.resolve(new Response(null, { status: 201 }));
  const table = url.pathname.split("/").pop()!;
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
