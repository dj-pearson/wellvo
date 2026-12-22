import { assert, assertEquals, assertRejects, assertThrows } from "std/assert/mod.ts";
import { Buffer } from "node:buffer";
import {
  APPLE_ROOT_CA_G3,
  APPLE_ROOT_CA_G3_SHA256,
  AppStoreJwsError,
  verifyAppleChain,
  verifyAppStoreTransaction,
} from "./app-store-jws.ts";
import {
  daysFromNow,
  INTERMEDIATE_OID,
  issue,
  LEAF_OID,
  makeChain,
  signTransaction,
  x5cOf,
} from "./app-store-jws_fixture.ts";
import type { Chain } from "./app-store-jws_fixture.ts";

// Apple's published certificates for App Store signing (public, no keys):
// AppleWWDRCAG6.cer, and the receipt-signing leaf Apple ships in the tests of
// its app-store-server-library. They show the parser reads the real thing.
const APPLE_WWDR_G6 =
  "MIIDFjCCApygAwIBAgIUIsGhRwp0c2nvU4YSycafPTjzbNcwCgYIKoZIzj0EAwMwZzEbMBkGA1UEAwwSQXBwbGUgUm9vdCBD" +
  "QSAtIEczMSYwJAYDVQQLDB1BcHBsZSBDZXJ0aWZpY2F0aW9uIEF1dGhvcml0eTETMBEGA1UECgwKQXBwbGUgSW5jLjELMAkG" +
  "A1UEBhMCVVMwHhcNMjEwMzE3MjAzNzEwWhcNMzYwMzE5MDAwMDAwWjB1MUQwQgYDVQQDDDtBcHBsZSBXb3JsZHdpZGUgRGV2" +
  "ZWxvcGVyIFJlbGF0aW9ucyBDZXJ0aWZpY2F0aW9uIEF1dGhvcml0eTELMAkGA1UECwwCRzYxEzARBgNVBAoMCkFwcGxlIElu" +
  "Yy4xCzAJBgNVBAYTAlVTMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEbsQKC94PrlWmZXnXgtxzdVJL8T0SGYngDRGpngn3N6PT" +
  "8JMEb7FDi4bBmPhCnZ3/sq6PF/cGcKXWsL5vOteRhyJ45x3ASP7cOB+aao90fcpxSv/EZFbniAbNgZGhIhpIo4H6MIH3MBIG" +
  "A1UdEwEB/wQIMAYBAf8CAQAwHwYDVR0jBBgwFoAUu7DeoVgziJqkipnevr3rr9rLJKswRgYIKwYBBQUHAQEEOjA4MDYGCCsG" +
  "AQUFBzABhipodHRwOi8vb2NzcC5hcHBsZS5jb20vb2NzcDAzLWFwcGxlcm9vdGNhZzMwNwYDVR0fBDAwLjAsoCqgKIYmaHR0" +
  "cDovL2NybC5hcHBsZS5jb20vYXBwbGVyb290Y2FnMy5jcmwwHQYDVR0OBBYEFD8vlCNR01DJmig97bB85c+lkGKZMA4GA1Ud" +
  "DwEB/wQEAwIBBjAQBgoqhkiG92NkBgIBBAIFADAKBggqhkjOPQQDAwNoADBlAjBAXhSq5IyKogMCPtw490BaB677CaEGJXuf" +
  "QB/EqZGd6CSjiCtOnuMTbXVXmxxcxfkCMQDTSPxarZXvNrkxU3TkUMI33yzvFVVRT4wxWJC994OsdcZ4+RGNsYDyR5gmdr0n" +
  "DGg=";
const APPLE_RECEIPT_SIGNING =
  "MIIEMTCCA7agAwIBAgIQR8KHzdn554Z/UoradNx9tzAKBggqhkjOPQQDAzB1MUQwQgYDVQQDDDtBcHBsZSBXb3JsZHdpZGUg" +
  "RGV2ZWxvcGVyIFJlbGF0aW9ucyBDZXJ0aWZpY2F0aW9uIEF1dGhvcml0eTELMAkGA1UECwwCRzYxEzARBgNVBAoMCkFwcGxl" +
  "IEluYy4xCzAJBgNVBAYTAlVTMB4XDTI1MDkxOTE5NDQ1MVoXDTI3MTAxMzE3NDcyM1owgZIxQDA+BgNVBAMMN1Byb2QgRUND" +
  "IE1hYyBBcHAgU3RvcmUgYW5kIGlUdW5lcyBTdG9yZSBSZWNlaXB0IFNpZ25pbmcxLDAqBgNVBAsMI0FwcGxlIFdvcmxkd2lk" +
  "ZSBEZXZlbG9wZXIgUmVsYXRpb25zMRMwEQYDVQQKDApBcHBsZSBJbmMuMQswCQYDVQQGEwJVUzBZMBMGByqGSM49AgEGCCqG" +
  "SM49AwEHA0IABNnVvhcv7iT+7Ex5tBMBgrQspHzIsXRi0Yxfek7lv8wEmj/bHiWtNwJqc2BoHzsQiEjP7KFIIKg4Y8y0/nyn" +
  "uAmjggIIMIICBDAMBgNVHRMBAf8EAjAAMB8GA1UdIwQYMBaAFD8vlCNR01DJmig97bB85c+lkGKZMHAGCCsGAQUFBwEBBGQw" +
  "YjAtBggrBgEFBQcwAoYhaHR0cDovL2NlcnRzLmFwcGxlLmNvbS93d2RyZzYuZGVyMDEGCCsGAQUFBzABhiVodHRwOi8vb2Nz" +
  "cC5hcHBsZS5jb20vb2NzcDAzLXd3ZHJnNjAyMIIBHgYDVR0gBIIBFTCCAREwggENBgoqhkiG92NkBQYBMIH+MIHDBggrBgEF" +
  "BQcCAjCBtgyBs1JlbGlhbmNlIG9uIHRoaXMgY2VydGlmaWNhdGUgYnkgYW55IHBhcnR5IGFzc3VtZXMgYWNjZXB0YW5jZSBv" +
  "ZiB0aGUgdGhlbiBhcHBsaWNhYmxlIHN0YW5kYXJkIHRlcm1zIGFuZCBjb25kaXRpb25zIG9mIHVzZSwgY2VydGlmaWNhdGUg" +
  "cG9saWN5IGFuZCBjZXJ0aWZpY2F0aW9uIHByYWN0aWNlIHN0YXRlbWVudHMuMDYGCCsGAQUFBwIBFipodHRwOi8vd3d3LmFw" +
  "cGxlLmNvbS9jZXJ0aWZpY2F0ZWF1dGhvcml0eS8wHQYDVR0OBBYEFIFioG4wMMVA1ku9zJmGNPAVn3eqMA4GA1UdDwEB/wQE" +
  "AwIHgDAQBgoqhkiG92NkBgsBBAIFADAKBggqhkjOPQQDAwNpADBmAjEA+qXnREC7hXIWVLsLxznjRpIzPf7VHz9V/CTm8+LJ" +
  "lrQepnmcPvGLNcX6XPnlcgLAAjEA5IjNZKgg5pQ79knF4IbTXdKv8vutIDMXDmjPVT3dGvFtsGRwXOywR2kZCdSrfeot";

const chain = makeChain();
const bundleId = "com.wellvo.ios";

const verify = (jws: string, trusted: Chain = chain, now?: Date) =>
  verifyAppStoreTransaction(jws, { bundleId, root: trusted.root.der, now });

async function rejects(reason: string, attempt: () => Promise<unknown>) {
  assertEquals((await assertRejects(attempt, AppStoreJwsError)).reason, reason);
}

Deno.test("the pinned root is the Apple Root CA - G3 that Apple publishes", async () => {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new Uint8Array(APPLE_ROOT_CA_G3)));
  assertEquals(Buffer.from(digest).toString("hex"), APPLE_ROOT_CA_G3_SHA256);
});

Deno.test("Apple's real certificates chain to the pinned root", () => {
  const x5c = [APPLE_RECEIPT_SIGNING, APPLE_WWDR_G6, Buffer.from(APPLE_ROOT_CA_G3).toString("base64")];
  assertEquals(verifyAppleChain(x5c, new Date("2026-06-01"), APPLE_ROOT_CA_G3).length, 91);
  for (const outside of ["2025-09-19T19:44:50Z", "2027-10-13T17:47:24Z"]) {
    const error = assertThrows(
      () => verifyAppleChain(x5c, new Date(outside), APPLE_ROOT_CA_G3),
      AppStoreJwsError,
    );
    assertEquals(error.reason, "certificate_not_valid_at_signing");
  }
});

Deno.test("a genuine transaction is accepted and read", async () => {
  const expires = daysFromNow(29);
  const jws = await signTransaction(chain, {
    expiresDate: expires.getTime(),
    appAccountToken: "AAAAAAAA-0000-4000-8000-000000000001",
  });
  const transaction = await verify(jws);
  assertEquals(transaction.productId, "net.wellvo.family.monthly");
  assertEquals(transaction.originalTransactionId, "1000");
  assertEquals(transaction.appAccountToken, "aaaaaaaa-0000-4000-8000-000000000001");
  assertEquals(transaction.endsAt, expires);
});

Deno.test("a refunded transaction ends at the refund, not at its expiry", async () => {
  const refunded = daysFromNow(-1);
  const jws = await signTransaction(chain, { revocationDate: refunded.getTime() });
  assertEquals((await verify(jws)).endsAt, refunded);
});

Deno.test("a tampered payload is rejected", async () => {
  const [header, , signature] = (await signTransaction(chain)).split(".");
  const [, otherPayload] = (await signTransaction(chain, { productId: "net.wellvo.familyplus.yearly" })).split(".");
  await rejects("bad_signature", () => verify(`${header}.${otherPayload}.${signature}`));
});

Deno.test("a chain that ends at another root is rejected", async () => {
  const other = makeChain();
  const jws = await signTransaction(other);
  await verify(jws, other);
  await rejects("untrusted_chain", () => verify(jws));
  await rejects("untrusted_chain", () => verifyAppStoreTransaction(jws, { bundleId }));
  // Naming the trusted root does not help when it did not issue the intermediate.
  const mixed = await signTransaction({ ...other, root: chain.root });
  await rejects("untrusted_chain", () => verify(mixed));
  // Nor does the genuine intermediate when it did not issue the leaf.
  const swapped = await signTransaction({ ...chain, leaf: other.leaf });
  await rejects("untrusted_chain", () => verify(swapped));
});

Deno.test("a leaf that had expired when it signed is rejected", async () => {
  const expired = makeChain({ leaf: { notAfter: daysFromNow(-1) } });
  await rejects("certificate_not_valid_at_signing", async () => verify(await signTransaction(expired), expired));
  // Signed while the certificate was valid: still a good purchase.
  await verify(await signTransaction(expired, { signedDate: daysFromNow(-2).getTime() }), expired);
});

Deno.test("certificates outside their dates are rejected wherever they sit", async () => {
  for (
    const bad of [
      makeChain({ leaf: { notBefore: daysFromNow(1) } }),
      makeChain({ intermediate: { notAfter: daysFromNow(-1) } }),
    ]
  ) {
    await rejects("certificate_not_valid_at_signing", async () => verify(await signTransaction(bad), bad));
  }
});

Deno.test("a signing date in the future is rejected", async () => {
  const jws = await signTransaction(chain, { signedDate: daysFromNow(1).getTime() });
  await rejects("malformed", () => verify(jws));
});

Deno.test("another app's transaction is rejected", async () => {
  await rejects("wrong_bundle_id", async () => verify(await signTransaction(chain, { bundleId: "com.example" })));
});

Deno.test("both Apple marker extensions are required, each in its own certificate", async () => {
  for (
    const bad of [
      makeChain({ leaf: { markers: [] } }),
      makeChain({ intermediate: { markers: [] } }),
      makeChain({ leaf: { markers: [INTERMEDIATE_OID] }, intermediate: { markers: [LEAF_OID] } }),
      makeChain({ leaf: { isCA: true } }),
    ]
  ) {
    await rejects("not_an_app_store_certificate", async () => verify(await signTransaction(bad), bad));
  }
});

Deno.test("an intermediate that is not a CA cannot issue a leaf", async () => {
  const bad = makeChain({ intermediate: { isCA: false } });
  await rejects("untrusted_chain", async () => verify(await signTransaction(bad), bad));
});

Deno.test("a leaf naming a different issuer is rejected", async () => {
  const bad = makeChain({ leaf: { issuer: "Someone else" } });
  await rejects("untrusted_chain", async () => verify(await signTransaction(bad), bad));
});

Deno.test("an unknown critical extension is rejected", async () => {
  const bad = makeChain({ leaf: { criticalMarker: "1.2.3.4" } });
  await rejects("malformed", async () => verify(await signTransaction(bad), bad));
});

Deno.test("other algorithms and incomplete headers are rejected", async () => {
  for (
    const header of [{ alg: "none" }, { alg: "HS256" }, { crit: ["x"] }, { x5c: undefined }, {
      x5c: x5cOf(chain).slice(0, 2),
    }, { x5c: ["AAAA", ...x5cOf(chain).slice(1)] }]
  ) {
    await rejects("malformed", async () => verify(await signTransaction(chain, {}, header)));
  }
  for (const jws of ["", "a.b", "a.b.c", "!.!.!", "bnVsbA.bnVsbA."]) {
    await rejects("malformed", () => verify(jws));
  }
});

Deno.test("transactions missing a field or from a local StoreKit file are rejected", async () => {
  for (
    const payload of [
      { signedDate: undefined },
      { originalTransactionId: undefined },
      { purchaseDate: "2026-01-01" },
      { environment: "Xcode" },
    ]
  ) {
    await rejects("malformed", async () => verify(await signTransaction(chain, payload)));
  }
});

Deno.test("no certificate with a changed byte is accepted", () => {
  const x5c = x5cOf(chain);
  for (const position of [0, 1]) {
    const original = Buffer.from(x5c[position], "base64");
    for (let i = 0; i < original.length; i += 5) {
      const changed = Buffer.from(new Uint8Array(original));
      changed[i] ^= 0x01;
      const bad = [...x5c];
      bad[position] = changed.toString("base64");
      assertThrows(() => verifyAppleChain(bad, new Date(), chain.root.der));
    }
  }
  assert(verifyAppleChain(x5c, new Date(), chain.root.der));
});

Deno.test("a self-issued certificate cannot stand in for the root", () => {
  const fake = issue({ subject: "Root", issuer: "Root", isCA: true });
  const error = assertThrows(
    () => verifyAppleChain(x5cOf({ ...chain, root: fake }), new Date(), chain.root.der),
    AppStoreJwsError,
  );
  assertEquals(error.reason, "untrusted_chain");
});
