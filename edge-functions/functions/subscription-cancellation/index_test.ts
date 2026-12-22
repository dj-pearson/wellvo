import { assertEquals } from "std/assert/mod.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";

const OWNER = "aaaaaaaa-0000-4000-8000-000000000001";
const OTHER = "bbbbbbbb-0000-4000-8000-000000000002";

const asUser: AuthResult = { authenticated: true, isServiceRole: false, userId: OWNER };
const asService: AuthResult = { authenticated: true, isServiceRole: true };

/** Returns the status, whose family was looked up and what was written to it. */
async function cancel(body: unknown, auth: AuthResult) {
  const { result, calls } = await withFakeDb({}, ({ method }) =>
    method === "GET"
      ? {
        status: 200,
        body: { id: "family", subscription_tier: "family", subscription_expires_at: "2999-01-01T00:00:00Z" },
      }
      : { status: 204, body: null }, async () => {
    const { handleSubscriptionCancellation } = await import("./index.ts");
    const res = await handleSubscriptionCancellation(
      new Request("http://edge.test/subscription-cancellation", { method: "POST", body: JSON.stringify(body) }),
      auth,
    );
    await res.body?.cancel();
    return res.status;
  });
  return {
    status: result,
    owners: calls.filter((c) => c.method === "GET").map((c) => c.query.get("owner_id")),
    writes: calls.filter((c) => c.method === "PATCH").map((c) => c.body),
  };
}

const cancelled = [{ subscription_status: "cancelled" }];

Deno.test("an owner cancels their own subscription, named or not", async () => {
  const expected = { status: 200, owners: [`eq.${OWNER}`], writes: cancelled };
  assertEquals(await cancel({}, asUser), expected);
  assertEquals(await cancel({ app_account_token: "" }, asUser), expected);
  assertEquals(await cancel({ app_account_token: OWNER }, asUser), expected);
  // iOS sends UUIDs in upper case.
  assertEquals((await cancel({ app_account_token: OWNER.toUpperCase() }, asUser)).writes, cancelled);
});

Deno.test("naming someone else's account is refused before anything is read or written", async () => {
  assertEquals(await cancel({ app_account_token: OTHER }, asUser), { status: 403, owners: [], writes: [] });
});

Deno.test("an account id that is not a UUID is refused", async () => {
  assertEquals(await cancel({ app_account_token: "x" }, asUser), { status: 400, owners: [], writes: [] });
});

Deno.test("service role may cancel for a named account but must name one", async () => {
  assertEquals(await cancel({ app_account_token: OTHER }, asService), {
    status: 200,
    owners: [`eq.${OTHER}`],
    writes: cancelled,
  });
  assertEquals((await cancel({}, asService)).status, 400);
});
