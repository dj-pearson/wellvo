import { assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import { sendEmail } from "./email.ts";
import type { EmailResult } from "./email.ts";

// TOP-012. The real fetch against a provider on this machine. Needs
// --allow-net=127.0.0.1, which CI passes; skipped without it.
const net = Deno.permissions.querySync({ name: "net", host: "127.0.0.1" }).state === "granted";

async function withProvider(
  answer: (body: unknown, headers: Headers) => Response | Promise<Response>,
  run: (requests: { path: string; headers: Headers; body: unknown }[]) => Promise<void>,
) {
  const requests: { path: string; headers: Headers; body: unknown }[] = [];
  const server = Deno.serve({ hostname: "127.0.0.1", port: 0, onListen: () => {} }, async (req) => {
    const body = await req.json();
    requests.push({ path: `${req.method} ${new URL(req.url).pathname}`, headers: req.headers, body });
    return await answer(body, req.headers);
  });
  const realGet = Deno.env.get;
  const env: Record<string, string> = {
    RESEND_API_KEY: "test",
    EMAIL_FROM: "alerts@example.test",
    EMAIL_LINK_SECRET: "x",
    RESEND_API_URL: `http://127.0.0.1:${server.addr.port}`,
  };
  Deno.env.get = (name) => env[name];
  try {
    await run(requests);
  } finally {
    Deno.env.get = realGet;
    await server.shutdown();
  }
}

const send = (): Promise<EmailResult> =>
  sendEmail({
    to: "owner@example.test",
    subject: "Subject",
    html: "<p>\u00e9</p>",
    text: "\u00e9",
    headers: { "List-Unsubscribe": "<https://edge.test>" },
    idempotencyKey: "key-1",
  });

Deno.test({
  name: "an email over a real connection",
  ignore: !net,
  fn: () =>
    withProvider(() => Response.json({ id: "message" }), async (requests) => {
      assertEquals(await send(), { success: true, id: "message" });
      const [{ path, headers, body }] = requests;
      assertEquals(
        [path, headers.get("authorization"), headers.get("idempotency-key"), headers.get("content-type")],
        ["POST /emails", "Bearer test", "key-1", "application/json"],
      );
      assertEquals(body, {
        from: "alerts@example.test",
        to: ["owner@example.test"],
        subject: "Subject",
        html: "<p>\u00e9</p>",
        text: "\u00e9",
        headers: { "List-Unsubscribe": "<https://edge.test>" },
      });
    }),
});

Deno.test({
  name: "a provider that is broken, or gone, is a failure to retry and not an exception",
  ignore: !net,
  fn: async () => {
    await withProvider(() => new Response("<html>bad gateway</html>", { status: 502 }), async () => {
      const result = await send();
      assertEquals([result.success, result.final], [false, false]);
      assertStringIncludes(result.error!, "HTTP 502");
    });
    // Port 1 refuses connections.
    const realGet = Deno.env.get;
    Deno.env.get = (name) => name === "RESEND_API_URL" ? "http://127.0.0.1:1" : "x";
    try {
      const result = await send();
      assertEquals([result.success, result.final], [false, undefined]);
    } finally {
      Deno.env.get = realGet;
    }
  },
});
