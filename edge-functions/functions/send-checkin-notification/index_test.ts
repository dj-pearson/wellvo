import { assertEquals } from "std/assert/mod.ts";

// TOP-006. A prompt that failed is retried by exactly one thing: its log row, or
// (when no row could be written) the dispatch outbox, which resends on a 503 and
// takes 2xx and 404 as final.

const key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const pkcs8 = btoa(String.fromCharCode(...new Uint8Array(await crypto.subtle.exportKey("pkcs8", key.privateKey))));
const env: Record<string, string> = {
  SUPABASE_URL: "http://db.test",
  SUPABASE_SERVICE_ROLE_KEY: "test-key",
  APNS_KEY_ID: "KEY",
  APNS_TEAM_ID: "TEAM",
  // Made up for this run.
  APNS_PRIVATE_KEY: btoa(`-----BEGIN PRIVATE KEY-----\n${pkcs8}\n-----END PRIVATE KEY-----`),
};

type Reply = { status: number; body: unknown };
const down: Reply = { status: 503, body: { message: "starting up" } };
interface Call { method: string; table: string; query: Record<string, string>; body?: Record<string, unknown> }

let replies: (c: Call) => Reply | undefined;
let pushStatus: Record<string, number | "throw">;
let pushes: { device: string; request: string; title: string; body: string; collapseId: string | null }[];
let writes: Call[];

const fakeFetch: typeof fetch = (input, init) => {
  const url = new URL(input instanceof Request ? input.url : String(input));
  const { method = "GET", headers, body } = init as { method?: string; headers?: HeadersInit; body?: string };
  if (url.pathname.startsWith("/3/device/")) {
    const device = url.pathname.split("/").pop()!;
    const { checkin_request_id: request, aps } = JSON.parse(body!);
    pushes.push({ device, request, ...aps.alert, collapseId: new Headers(headers).get("apns-collapse-id") });
    const status = pushStatus[device] ?? 200;
    if (status === "throw") return Promise.reject(new Error("connection reset"));
    return Promise.resolve(status === 200 ? new Response(null) : Response.json({ reason: `HTTP ${status}` }, { status }));
  }
  if (url.host !== "db.test") throw new Error(`unexpected request to ${url.host}`);
  const call: Call = {
    method,
    table: url.pathname.split("/").pop()!,
    query: Object.fromEntries(url.searchParams),
    body: body ? JSON.parse(body) : undefined,
  };
  if (method !== "GET") writes.push(call);
  const reply = replies(call);
  if (method !== "GET") return Promise.resolve(reply ? Response.json(reply.body, { status: reply.status }) : new Response(null, { status: 201 }));
  const defaults: Record<string, unknown[]> = {
    push_tokens: [{ token: "phone", platform: "ios" }, { token: "tablet", platform: "ios" }],
    checkin_requests: [{ id: "request", slot_key: null }],
    users: [{ display_name: "Test" }],
    family_members: [{ id: "member" }],
    receiver_settings: [{ receiver_mode: "standard" }],
  };
  const { status, body: rows } = reply ?? { status: 200, body: defaults[call.table] };
  if (status !== 200) return Promise.resolve(Response.json(rows, { status }));
  const list = rows as unknown[];
  if (!new Headers(headers).get("Accept")?.includes("vnd.pgrst.object")) return Promise.resolve(Response.json(list));
  return Promise.resolve(
    list.length === 1 ? Response.json(list[0]) : Response.json({ code: "PGRST116", details: "The result contains 0 rows" }, { status: 406 }),
  );
};

async function run(options: {
  replies?: typeof replies;
  pushStatus?: typeof pushStatus;
  retry?: boolean;
} = {}) {
  const realGet = Deno.env.get;
  const realFetch = globalThis.fetch;
  const realError = console.error;
  replies = options.replies ?? (() => undefined);
  pushStatus = options.pushStatus ?? {};
  pushes = [];
  writes = [];
  Deno.env.get = (name) => env[name];
  globalThis.fetch = fakeFetch;
  console.error = () => {};
  try {
    const { handleSendCheckinNotification } = await import("./index.ts");
    const res = await handleSendCheckinNotification(
      new Request("http://edge.test/send-checkin-notification", {
        method: "POST",
        body: JSON.stringify({
          receiver_id: "receiver",
          family_id: "family",
          type: "scheduled",
          ...(options.retry ? { is_retry: true, notification_log_id: "log" } : {}),
        }),
      }),
      { authenticated: true, isServiceRole: true },
    );
    return { status: res.status, body: await res.json() };
  } finally {
    console.error = realError;
    Deno.env.get = realGet;
    globalThis.fetch = realFetch;
  }
}

const logWrites = () => writes.filter((w) => w.table === "notification_log");
const minutesAhead = (iso: unknown) => Math.round((Date.parse(String(iso)) - Date.now()) / 60_000);

Deno.test("a prompt that every device refused is one failed row, due a retry in 2 minutes", async () => {
  const result = await run({ pushStatus: { phone: 500, tablet: "throw" } });
  assertEquals(result, { status: 200, body: { success: false, sent: 0, failed: 2 } });
  assertEquals(logWrites().length, 1);
  const { next_retry_at, ...row } = logWrites()[0].body!;
  assertEquals(minutesAhead(next_retry_at), 2);
  assertEquals(row, {
    user_id: "receiver",
    checkin_request_id: "request",
    type: "checkin_reminder",
    status: "failed",
    error_message: "push failed on 2 device(s): HTTP 500, connection reset",
    max_retries: 3,
  });
});

Deno.test("one device accepting it is a sent row", async () => {
  const result = await run({ pushStatus: { phone: 410 } });
  assertEquals(result, { status: 200, body: { success: true, sent: 1, failed: 1 } });
  assertEquals(logWrites().map((w) => w.body!.status), ["sent"]);
  assertEquals(minutesAhead(logWrites()[0].body!.next_retry_at), 2);
  assertEquals(writes.filter((w) => w.table === "push_tokens").map((w) => w.query.token), ["eq.phone"]);
});

Deno.test("no push token is still a 404, and now leaves a failed row with the reason", async () => {
  const result = await run({ replies: (c) => c.table === "push_tokens" ? { status: 200, body: [] } : undefined });
  assertEquals(result.status, 404);
  assertEquals(logWrites().length, 1);
  const row = logWrites()[0].body!;
  assertEquals([row.status, row.error_message, minutesAhead(row.next_retry_at)], ["failed", "no active push tokens", 2]);
});

Deno.test("a failure that could not be recorded is left to the outbox", async () => {
  const noLog = (c: Call) => c.table === "notification_log" && c.method === "POST" ? down : undefined;
  assertEquals((await run({ replies: noLog, pushStatus: { phone: 500, tablet: 500 } })).status, 503);
  assertEquals(
    (await run({ replies: (c) => c.table === "push_tokens" ? { status: 200, body: [] } : noLog(c) })).status,
    503,
  );
  assertEquals((await run({ replies: noLog })).status, 200, "sent: a resend would only repeat it");
});

Deno.test("an unreadable request asks for a resend instead of prompting without one", async () => {
  assertEquals((await run({ replies: (c) => c.table === "checkin_requests" ? down : undefined })).status, 503);
  assertEquals(pushes, []);
});

const logRow = (c: Call) =>
  c.table === "notification_log" && c.method === "GET" ? { status: 200, body: [{ checkin_request_id: "older-request" }] } : undefined;

Deno.test("a retry goes out for its own request and updates its own row", async () => {
  const result = await run({
    retry: true,
    replies: (c) =>
      logRow(c) ?? (c.table === "checkin_requests" ? { status: 200, body: [{ id: c.query.id.slice(3), slot_key: null }] } : undefined),
  });
  assertEquals(result.status, 200);
  assertEquals(pushes.map((p) => p.request), ["older-request", "older-request"]);
  assertEquals(logWrites(), [{
    method: "PATCH",
    table: "notification_log",
    query: { id: "eq.log", delivery_confirmed_at: "is.null" },
    body: { status: "sent", error_message: null },
  }]);
});

Deno.test("a retry of an on-demand prompt still says who is asking", async () => {
  await run({
    retry: true,
    replies: (c) => {
      if (c.table === "checkin_requests") {
        return { status: 200, body: [{ id: "older-request", slot_key: null, type: "on_demand", requested_by: "owner" }] };
      }
      return logRow(c) ??
        (c.table === "users" ? { status: 200, body: [{ display_name: c.query.id === "eq.owner" ? "Olive" : "Rae" }] } : undefined);
    },
  });
  const { title, body, collapseId } = pushes[0];
  assertEquals([title, body, collapseId], [
    "Someone is checking on you",
    "Olive is checking on you. Tap to let them know you're OK.",
    "ondemand-family",
  ]);
});

Deno.test("a retry is dropped once the request is answered or the prompt confirmed", async () => {
  const none = { status: 200, body: [] };
  // The rows exist; only the filter that excludes them makes them disappear.
  const excludedBy: [table: string, column: string, filter: string][] = [
    ["checkin_requests", "status", "eq.pending"],
    ["notification_log", "delivery_confirmed_at", "is.null"],
  ];
  for (const [table, column, filter] of excludedBy) {
    const result = await run({
      retry: true,
      replies: (c) => c.table === table && c.query[column] === filter ? none : logRow(c),
    });
    assertEquals(result, { status: 200, body: { success: true, skipped: "nothing_to_retry" } });
    assertEquals([pushes, writes], [[], []]);
  }
});
