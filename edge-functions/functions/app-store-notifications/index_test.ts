import { assertEquals } from "std/assert/mod.ts";
import { verifyAppStoreNotification } from "../../shared/app-store-jws.ts";
import {
  daysFromNow,
  makeChain,
  signJws,
  signNotification,
  signTransaction,
} from "../../shared/app-store-jws_fixture.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";
import type { Reply } from "../../shared/fake-db_fixture.ts";

const OWNER = "aaaaaaaa-0000-4000-8000-000000000001";
const chain = makeChain();

async function send(
  body: BodyInit | null,
  { reply = { status: 200, body: "applied" } as Reply, method = "POST", trustTestRoot = true } = {},
) {
  const { result, calls } = await withFakeDb({}, () => reply, async () => {
    const { handleAppStoreNotifications } = await import("./index.ts");
    const res = await handleAppStoreNotifications(
      new Request("http://edge.test/app-store-notifications", { method, body }),
      { authenticated: false, isServiceRole: false },
      trustTestRoot ? (jws, options) => verifyAppStoreNotification(jws, { ...options, root: chain.root.der }) : undefined,
    );
    await res.body?.cancel();
    return res.status;
  });
  return { status: result, calls };
}

const sendSigned = async (signedPayload: unknown | Promise<unknown>, options = {}) =>
  await send(JSON.stringify({ signedPayload: await signedPayload }), options);

const transaction = (payload: Record<string, unknown> = {}, by = chain) =>
  signTransaction(by, { appAccountToken: OWNER, ...payload });

/** Replaces the payload and keeps the signature. */
const tamper = async (jws: Promise<string>, change: (payload: Record<string, unknown>) => unknown) => {
  const [header, payload, signature] = (await jws).split(".");
  const changed = JSON.stringify(change(JSON.parse(atob(payload.replaceAll("-", "+").replaceAll("_", "/")))));
  return [header, btoa(changed).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", ""), signature].join(".");
};

Deno.test("a verified renewal is passed to the database once, from the signed values", async () => {
  const purchaseDate = daysFromNow(-1), expiresDate = daysFromNow(29), signedDate = new Date();
  const { status, calls } = await sendSigned(signNotification(chain, "DID_RENEW", {
    signedTransactionInfo: await transaction({
      appAccountToken: OWNER.toUpperCase(),
      purchaseDate: +purchaseDate,
      expiresDate: +expiresDate,
      signedDate: +signedDate,
    }),
  }, { subtype: "BILLING_RECOVERY", signedDate: +signedDate }));
  assertEquals(status, 200);
  assertEquals(calls.map((c) => [c.method, c.target]), [["POST", "rpc/apply_app_store_notification"]]);
  assertEquals(calls[0].body, {
    p_notification_uuid: "cccccccc-0000-4000-8000-000000000003",
    p_type: "DID_RENEW",
    p_signed_at: signedDate.toISOString(),
    p_subtype: "BILLING_RECOVERY",
    p_environment: "Production",
    p_account_token: OWNER,
    p_original_transaction_id: "1000",
    p_transaction_id: "2000",
    p_product_id: "net.wellvo.family.monthly",
    p_purchased_at: purchaseDate.toISOString(),
    p_transaction_signed_at: signedDate.toISOString(),
    p_expires_at: expiresDate.toISOString(),
    p_ends_at: expiresDate.toISOString(),
    p_grace_until: null,
    p_tier: "family",
    p_max_receivers: 3,
    p_max_viewers: 5,
  });
});

Deno.test("a refund and a billing grace period carry their dates", async () => {
  const expiresDate = daysFromNow(29), revocationDate = daysFromNow(-1), grace = daysFromNow(16);
  const refund = await sendSigned(signNotification(chain, "REFUND", {
    signedTransactionInfo: await transaction({ expiresDate: +expiresDate, revocationDate: +revocationDate }),
  }));
  const refunded = refund.calls[0].body as Record<string, unknown>;
  assertEquals([refunded.p_expires_at, refunded.p_ends_at], [expiresDate, revocationDate].map((d) => d.toISOString()));

  const failed = await sendSigned(signNotification(chain, "DID_FAIL_TO_RENEW", {
    signedTransactionInfo: await transaction(),
    signedRenewalInfo: await signJws(chain, { gracePeriodExpiresDate: +grace }),
  }));
  assertEquals((failed.calls[0].body as Record<string, unknown>).p_grace_until, grace.toISOString());
});

Deno.test("types this server does not know are stored and acknowledged", async () => {
  const unknown: Promise<string>[] = [
    signNotification(chain, "TEST"),
    signNotification(chain, "SOMETHING_NEW", { signedTransactionInfo: await transaction() }),
    signNotification(chain, "RENEWAL_EXTENSION", {}, { data: undefined, summary: { bundleId: "com.wellvo.ios" } }),
    signNotification(chain, "SUBSCRIBED", {
      signedTransactionInfo: await transaction({ productId: "net.wellvo.addon.receiver" }),
    }),
  ];
  for (const payload of unknown) {
    const { status, calls } = await sendSigned(payload, { reply: { status: 200, body: "stored" } });
    assertEquals([status, calls.length], [200, 1]);
    // No plan is claimed for something that is not one.
    const { p_tier, p_product_id } = calls[0].body as Record<string, unknown>;
    if (p_product_id !== "net.wellvo.family.monthly") assertEquals(p_tier, null);
  }
});

Deno.test("anything not signed by Apple for this app gets a 401 and touches nothing", async () => {
  const other = makeChain();
  const good = async () => signNotification(chain, "DID_RENEW", { signedTransactionInfo: await transaction() });
  assertEquals((await sendSigned(good())).status, 200, "the untampered payload is accepted");

  const refused: Record<string, unknown> = {
    "changed type": tamper(good(), (p) => ({ ...p, notificationType: "SUBSCRIBED" })),
    "changed data": tamper(good(), (p) => ({ ...p, data: { ...(p.data as object), environment: "Sandbox" } })),
    "another root": signNotification(other, "DID_RENEW", { signedTransactionInfo: await transaction() }),
    "transaction from another root": signNotification(chain, "DID_RENEW", {
      signedTransactionInfo: await transaction({}, other),
    }),
    "changed transaction": signNotification(chain, "DID_RENEW", {
      signedTransactionInfo: await tamper(transaction(), (p) => ({ ...p, expiresDate: 4e12 })),
    }),
    "renewal info from another root": signNotification(chain, "DID_FAIL_TO_RENEW", {
      signedTransactionInfo: await transaction(),
      signedRenewalInfo: await signJws(other, { gracePeriodExpiresDate: 4e12 }),
    }),
    "another app": signNotification(chain, "DID_RENEW", { bundleId: "com.example" }),
    "another app's transaction": signNotification(chain, "DID_RENEW", {
      signedTransactionInfo: await transaction({ bundleId: "com.example" }),
    }),
    "no app named": signNotification(chain, "TEST", {}, { data: undefined }),
    "no notification id": signNotification(chain, "TEST", {}, { notificationUUID: undefined }),
    "expired signing certificate": signNotification(
      { ...makeChain({ leaf: { notAfter: daysFromNow(-1) } }), root: chain.root },
      "TEST",
    ),
    // What the app holds is signed by Apple too, but is not a notification.
    "a bare transaction": transaction(),
    "not a JWS": "x",
    "not a string": { a: 1 },
    "nothing": undefined,
  };
  for (const [what, payload] of Object.entries(refused)) {
    assertEquals(await sendSigned(payload), { status: 401, calls: [] }, what);
  }
  for (const body of ["", "{", "null", "[]", JSON.stringify({ signedPayload: "x".repeat(200_000) })]) {
    assertEquals(await send(body), { status: 401, calls: [] }, body.slice(0, 20));
  }
  // By default only Apple's own root is trusted.
  assertEquals(await sendSigned(good(), { trustTestRoot: false }), { status: 401, calls: [] });
});

Deno.test("a failed write asks Apple to send it again, also before migration 00059", async () => {
  const payload = await signNotification(chain, "DID_RENEW", { signedTransactionInfo: await transaction() });
  for (
    const reply of [
      { status: 500, body: { message: "down" } },
      { status: 404, body: { code: "PGRST202", message: "function not found" } },
    ]
  ) assertEquals((await sendSigned(payload, { reply })).status, 503);
});

Deno.test("only POST is served", async () => {
  assertEquals(await send(null, { method: "GET" }), { status: 405, calls: [] });
});
