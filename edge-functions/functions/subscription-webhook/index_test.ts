import { assertEquals, assertThrows } from "std/assert/mod.ts";
import { verifyAppStoreTransaction } from "../../shared/app-store-jws.ts";
import { daysFromNow, makeChain, signTransaction } from "../../shared/app-store-jws_fixture.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Reply } from "../../shared/fake-db_fixture.ts";
import { parseVerificationMode } from "../../shared/subscription-verification.ts";

const OWNER = "aaaaaaaa-0000-4000-8000-000000000001";
const OTHER = "bbbbbbbb-0000-4000-8000-000000000002";
const FAMILY = "net.wellvo.family.monthly";
const FAMILY_PLUS = "net.wellvo.familyplus.monthly";
const ADDON = "net.wellvo.addon.receiver";

const chain = makeChain();
const asUser: AuthResult = { authenticated: true, isServiceRole: false, userId: OWNER };

const recorded = (outcome = "recorded", active_addons: string[] = []): Reply => ({
  status: 200,
  body: { outcome, active_addons },
});
const noSuchFunction: Reply = { status: 404, body: { code: "PGRST202", message: "function not found" } };

/** What the iOS app sends. CLIENT_EXPIRY differs from anything in a signed payload. */
const CLIENT_EXPIRY = "2030-01-01T00:00:00Z";
const request = (overrides: Record<string, unknown> = {}) => ({
  product_id: FAMILY,
  transaction_id: "2000",
  original_id: "1000",
  expiration_date: CLIENT_EXPIRY,
  app_account_token: OWNER.toUpperCase(),
  ...overrides,
});

const signed = (payload: Record<string, unknown> = {}, by = chain) =>
  signTransaction(by, { appAccountToken: OWNER, ...payload });

async function post(
  mode: string | undefined,
  body: unknown,
  {
    record = recorded(),
    addons = { status: 200, body: [] } as Reply,
    tier = "family",
    seats = { max_receivers: 3, max_viewers: 5 },
    ownsFamily = true,
    auth = asUser,
  } = {},
) {
  const env: Record<string, string> = mode === undefined ? {} : { SUBSCRIPTION_VERIFICATION_MODE: mode };
  const { result, calls } = await withFakeDb(env, ({ method, target }) => {
    if (target === "rpc/record_app_store_transaction") return record;
    if (target === "rpc/active_app_store_addons") return addons;
    if (method !== "GET") return { status: 204, body: null };
    if (target === "users") return { status: 200, body: { id: OWNER } };
    return ownsFamily
      ? { status: 200, body: { id: "family", subscription_tier: tier, ...seats } }
      : { status: 406, body: { code: "PGRST116", message: "no rows" } };
  }, async () => {
    const { handleSubscriptionWebhook } = await import("./index.ts");
    const res = await handleSubscriptionWebhook(
      new Request("http://edge.test/subscription-webhook", { method: "POST", body: JSON.stringify(body) }),
      auth,
      (jws, options) => verifyAppStoreTransaction(jws, { ...options, root: chain.root.der }),
    );
    return { status: res.status, body: await res.json() };
  });
  const rpc = (name: string) => calls.filter((c) => c.target === `rpc/${name}`).map((c) => c.body);
  return {
    ...result,
    updates: calls.filter((c) => c.method === "PATCH").map((c) => c.body as Record<string, unknown>),
    recordedAs: rpc("record_app_store_transaction") as Record<string, unknown>[],
    increments: rpc("increment_max_receivers").length,
  };
}

/** The write every build got before this check existed. */
const asBefore = {
  subscription_tier: "family",
  subscription_status: "active",
  subscription_expires_at: CLIENT_EXPIRY,
  max_receivers: 3,
  max_viewers: 5,
};

Deno.test("a request without a verified purchase keeps the paid extra seat", async () => {
  // Lowering max_receivers deactivates the newest receiver (migration 00005).
  const older = await post("log", request(), { addons: { status: 200, body: [ADDON] } });
  assertEquals([older.updates[0].max_receivers, older.updates[0].max_viewers], [4, 5]);

  const seats = { max_receivers: 4, max_viewers: 5 };
  const down: Reply = { status: 500, body: { message: "down" } };
  for (const body of [request(), request({ signed_transaction: await signed() })]) {
    const unknown = await post("log", body, { record: down, addons: down, seats });
    assertEquals([unknown.status, unknown.updates[0].max_receivers], [200, 4]);
    // An upgrade still gets its seats.
    const smaller = { max_receivers: 1, max_viewers: 3 };
    const upgraded = await post("log", body, { record: down, addons: down, seats: smaller });
    assertEquals([upgraded.updates[0].max_receivers, upgraded.updates[0].max_viewers], [3, 5]);
  }
  // A real downgrade still lowers the limits when the add-ons are known.
  const downgraded = await post("log", request(), { tier: "family_plus", seats: { max_receivers: 6, max_viewers: 10 } });
  assertEquals(downgraded.updates, [asBefore]);
});

Deno.test("a purchase is not tied to a user who owns no family", async () => {
  for (const product of [FAMILY, ADDON]) {
    const body = request({
      product_id: product,
      app_account_token: "",
      signed_transaction: await signed({ productId: product, appAccountToken: undefined }),
    });
    for (const mode of ["log", "enforce"]) {
      const result = await post(mode, body, { ownsFamily: false });
      assertEquals([result.status, result.recordedAs, result.updates], [404, [], []]);
    }
  }
});

const invalid: Record<string, () => Promise<unknown>> = {
  "no signed transaction": () => Promise.resolve(undefined),
  "an empty signed transaction": () => Promise.resolve(""),
  "a signed transaction that is not a string": () => Promise.resolve({ a: 1 }),
  "text that is not a JWS": () => Promise.resolve("not-a-jws"),
  "a chain with another root": () => signed({}, makeChain()),
  "a changed payload": async () => {
    const [header, , signature] = (await signed()).split(".");
    return `${header}.${(await signed({ expiresDate: 4e12 })).split(".")[1]}.${signature}`;
  },
  "an expired leaf": () => signed({}, { ...makeChain({ leaf: { notAfter: daysFromNow(-1) } }) }),
  "another app's transaction": () => signed({ bundleId: "com.example" }),
  "a transaction for another product": () => signed({ productId: FAMILY_PLUS }),
  "a transaction bought by another account": () => signed({ appAccountToken: OTHER }),
  "a transaction with no account when the request names one": () => signed({ appAccountToken: undefined }),
};

for (const [what, make] of Object.entries(invalid)) {
  Deno.test(`${what}: log mode serves it as before, enforce mode writes nothing`, async () => {
    const body = request({ signed_transaction: await make() });
    for (const mode of [undefined, "log"]) {
      const logged = await post(mode, body);
      assertEquals(logged.status, 200);
      assertEquals(logged.body, { success: true, tier: "family" });
      assertEquals(logged.updates, [asBefore]);
      assertEquals(logged.recordedAs, []);
    }
    const enforced = await post("enforce", body);
    assertEquals(enforced.status, 403);
    assertEquals([enforced.updates, enforced.recordedAs], [[], []]);
  });
}

for (const mode of ["log", "enforce"]) {
  Deno.test(`${mode}: a verified purchase is applied with the signed expiry`, async () => {
    const expires = daysFromNow(29);
    const result = await post(mode, request({ signed_transaction: await signed({ expiresDate: expires.getTime() }) }));
    assertEquals(result.status, 200);
    assertEquals(result.updates, [{ ...asBefore, subscription_expires_at: expires.toISOString() }]);
    assertEquals(result.recordedAs.length, 1);
    const [row] = result.recordedAs;
    assertEquals(row.p_original_transaction_id, "1000");
    assertEquals(row.p_ends_at, expires.toISOString());
    assertEquals(String(row.p_user_id).toLowerCase(), OWNER);
  });

  Deno.test(`${mode}: an older transaction does not undo a newer one`, async () => {
    const result = await post(mode, request({ signed_transaction: await signed() }), {
      record: recorded("superseded"),
    });
    assertEquals([result.status, result.updates], [200, []]);
  });

  Deno.test(`${mode}: an add-on sent again is counted, not added`, async () => {
    const body = request({ product_id: ADDON, signed_transaction: await signed({ productId: ADDON }) });
    for (let i = 0; i < 2; i++) {
      const result = await post(mode, body, { record: recorded("recorded", [ADDON]) });
      assertEquals(result.body, { success: true, addon: "receiver" });
      assertEquals(result.updates, [{ max_receivers: 4, max_viewers: 5 }]);
      assertEquals(result.increments, 0);
    }
    // Add-ons have never applied to the Caregiver plan.
    const caregiver = await post(mode, body, { record: recorded("recorded", [ADDON]), tier: "caregiver" });
    assertEquals([caregiver.status, caregiver.updates], [200, []]);
  });

  Deno.test(`${mode}: renewing the plan keeps the paid extra seat`, async () => {
    const result = await post(mode, request({ signed_transaction: await signed() }), {
      record: recorded("recorded", [ADDON]),
    });
    assertEquals([result.updates[0].max_receivers, result.updates[0].max_viewers], [4, 5]);
  });

  Deno.test(`${mode}: a purchase that carries no account is tied to whoever presents it`, async () => {
    const result = await post(
      mode,
      request({ app_account_token: "", signed_transaction: await signed({ appAccountToken: undefined }) }),
    );
    assertEquals([result.status, result.recordedAs[0].p_user_id], [200, OWNER]);
  });

  Deno.test(`${mode}: another owner's account is still refused`, async () => {
    const result = await post(mode, request({ app_account_token: OTHER }));
    assertEquals([result.status, result.updates], [403, []]);
  });
}

Deno.test("a purchase already tied to another account is refused under enforce", async () => {
  const body = request({ app_account_token: "", signed_transaction: await signed({ appAccountToken: undefined }) });
  const enforced = await post("enforce", body, { record: recorded("other_account") });
  assertEquals([enforced.status, enforced.updates], [409, []]);
  assertEquals((await post("log", body, { record: recorded("other_account") })).status, 200);
});

Deno.test("a purchase that expired or was refunded grants nothing under enforce", async () => {
  const past = daysFromNow(-1).getTime();
  for (const payload of [{ expiresDate: past }, { revocationDate: past }]) {
    const body = request({ signed_transaction: await signed(payload) });
    const enforced = await post("enforce", body);
    assertEquals([enforced.status, enforced.updates], [422, []]);
    // Log mode still answers as before, but never with the expiry the client claims.
    const logged = await post("log", body);
    assertEquals(logged.updates[0].subscription_expires_at, new Date(past).toISOString());
  }
});

Deno.test("before migration 00058, log mode serves the purchase and enforce asks for a retry", async () => {
  const expires = daysFromNow(29);
  const body = request({ signed_transaction: await signed({ expiresDate: expires.getTime() }) });
  const logged = await post("log", body, { record: noSuchFunction, addons: noSuchFunction });
  assertEquals(logged.updates, [{ ...asBefore, subscription_expires_at: expires.toISOString() }]);
  const enforced = await post("enforce", body, { record: noSuchFunction });
  assertEquals([enforced.status, enforced.updates], [503, []]);

  const addon = request({ product_id: ADDON, signed_transaction: await signed({ productId: ADDON }) });
  assertEquals((await post("log", addon, { record: noSuchFunction })).increments, 1);
});

Deno.test("an add-on or Play purchase without a transaction is served in log mode only", async () => {
  const addon = request({ product_id: ADDON });
  assertEquals((await post("log", addon)).increments, 1);
  assertEquals((await post("enforce", addon)).increments, 0);

  const play = { product_id: "net.dailyok.family.monthly", purchase_token: "t", platform: "android", order_id: "o" };
  assertEquals((await post("log", play)).updates, [{ ...asBefore, subscription_expires_at: null }]);
  assertEquals((await post("enforce", play)).status, 403);
});

Deno.test("the mode defaults to log and an unknown value throws", () => {
  assertEquals([undefined, "", " log "].map(parseVerificationMode), ["log", "log", "log"]);
  assertEquals(parseVerificationMode("enforce"), "enforce");
  for (const bad of ["Enforce", "on", "true", "enforced"]) assertThrows(() => parseVerificationMode(bad));
});
