import { assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Reply } from "../../shared/fake-db_fixture.ts";
import { EMAIL_ENV, quietly } from "../../shared/email_fixture.ts";
import { signLink } from "../../shared/email-links.ts";
import type { EmailLink } from "../../shared/email-links.ts";

const HOUR = 60 * 60_000;
const ACK: EmailLink = { action: "acknowledge", id: "event", expiresAt: Date.now() + HOUR };
const STOP = (category: "safety_alerts" | "lifecycle"): EmailLink => ({
  action: "unsubscribe",
  id: "user",
  category,
  expiresAt: Date.now() + HOUR,
});
const sign = (link: EmailLink) => signLink(EMAIL_ENV.EMAIL_LINK_SECRET, link);

async function open(
  method: string,
  action: string,
  token: string,
  reply: Reply = { status: 200, body: { outcome: "ready", receiver_name: "Rae" } },
  env: Record<string, string> = EMAIL_ENV,
) {
  const { result, calls } = await quietly(() =>
    withFakeDb(env, () => reply, async () => {
      const { handleEmailLink } = await import("./index.ts");
      const res = await handleEmailLink(
        new Request(`https://edge.test/email/${action}?token=${encodeURIComponent(token)}`, {
          method,
          // What a mail app sends for its own unsubscribe button (RFC 8058).
          body: method === "POST" ? "List-Unsubscribe=One-Click" : undefined,
        }),
      );
      return { status: res.status, headers: res.headers, page: await res.text() };
    })
  );
  return { ...result, calls };
}

Deno.test("opening the link only asks; the button confirms", async () => {
  const token = await sign(ACK);
  for (const method of ["GET", "HEAD"]) {
    const asked = await open(method, "acknowledge", token);
    assertEquals(asked.calls.map((c) => [c.target, c.body]), [
      ["rpc/acknowledge_from_email", { p_event_id: "event", p_confirm: false }],
    ]);
  }
  const { page, headers } = await open("GET", "acknowledge", token);
  assertStringIncludes(page, `<form method="post" action="?token=${encodeURIComponent(token)}">`);
  assertEquals(headers.get("Cache-Control"), "no-store");
  assertEquals(headers.get("Referrer-Policy"), "no-referrer");

  const done = await open("POST", "acknowledge", token, { status: 200, body: { outcome: "acknowledged", receiver_name: "Rae" } });
  assertEquals(done.calls.map((c) => c.body), [{ p_event_id: "event", p_confirm: true }]);
  assertStringIncludes(done.page, "You've got this".replace("'", "&#39;"));
  assertEquals(done.page.includes("<form"), false);
});

Deno.test("expired and tampered links never reach the database", async () => {
  const token = await sign(ACK);
  const expired = await sign({ ...ACK, expiresAt: Date.now() - 1 });
  const cases: [string, string, number][] = [
    ["acknowledge", expired, 410],
    ["acknowledge", token.replace(/^./, (c) => c === "e" ? "f" : "e"), 400],
    ["acknowledge", "", 400],
    // A link for one page is no good on the other.
    ["unsubscribe", token, 400],
    ["acknowledge", await sign(STOP("lifecycle")), 400],
  ];
  for (const [action, bad, status] of cases) {
    for (const method of ["GET", "POST"]) {
      const res = await open(method, action, bad);
      assertEquals([res.status, res.calls.length, res.page.includes("<form")], [status, 0, false]);
    }
  }
  const unset = await open("POST", "acknowledge", await signLink("x", ACK), undefined, {});
  assertEquals([unset.status, unset.calls.length], [400, 0], "no secret: nothing is trusted");
});

Deno.test("a replayed link says it was used", async () => {
  const res = await open("POST", "acknowledge", await sign(ACK), { status: 200, body: { outcome: "used" } });
  assertEquals(res.status, 409);
  assertStringIncludes(res.page, "already used");
});

Deno.test("names on the page are escaped", async () => {
  const name = `"Rae" & <b`;
  const ready = await open("GET", "acknowledge", await sign(ACK), { status: 200, body: { outcome: "ready", receiver_name: name } });
  const handled = await open("GET", "acknowledge", await sign(ACK), {
    status: 200,
    body: { outcome: "handled", receiver_name: "x", handled_by: name },
  });
  for (const { page } of [ready, handled]) {
    assertEquals(page.includes("<b\n") || page.includes(name), false);
    assertStringIncludes(page, "&quot;Rae&quot; &amp; &lt;b");
  }
});

Deno.test("unsubscribing writes one category and leaves the other out", async () => {
  for (const category of ["lifecycle", "safety_alerts"] as const) {
    const token = await sign(STOP(category));
    const asked = await open("GET", "unsubscribe", token);
    assertEquals([asked.status, asked.calls.length], [200, 0]);
    assertStringIncludes(asked.page, "<form");

    const done = await open("POST", "unsubscribe", token, { status: 204, body: null });
    assertEquals(done.status, 200);
    const [{ method, target, body }] = done.calls;
    const { updated_at: _, ...rest } = body as Record<string, unknown>;
    assertEquals([method, target, rest], ["POST", "email_preferences", { user_id: "user", [category]: false }]);
  }
});

Deno.test("a failure says nothing was changed", async () => {
  const down = { status: 503, body: { message: "starting up" } };
  for (const [action, link] of [["acknowledge", ACK], ["unsubscribe", STOP("lifecycle")]] as const) {
    const res = await open("POST", action, await sign(link), down);
    assertEquals(res.status, 503);
    assertStringIncludes(res.page, "nothing was changed");
  }
});

Deno.test("other methods are refused", async () => {
  assertEquals((await open("DELETE", "acknowledge", await sign(ACK))).status, 405);
});
