import { assertEquals } from "std/assert/mod.ts";
import { isSignedByTwilio, signTwilioRequest } from "./twilio-signature.ts";

// The example Twilio's own libraries test against (twilio-node, spec/unit/webhooks).
const TOKEN = "12345";
const URL_ = "https://mycompany.com/myapp.php?foo=1&bar=2";
const FORM = {
  CallSid: "CA1234567890ABCDE",
  Digits: "1234",
  From: "+14158675309",
  To: "+18005551212",
  Caller: "+14158675309",
};
const SIGNATURE = "RSOYDt4T1cUTdK1PDd93/VVr8B8=";
const check = (o: { token?: string; url?: string; form?: Record<string, string>; signature?: string | null }) =>
  isSignedByTwilio(o.token ?? TOKEN, o.url ?? URL_, new URLSearchParams(o.form ?? FORM), o.signature === undefined ? SIGNATURE : o.signature);

Deno.test("Twilio's published example verifies, and is what we compute", async () => {
  assertEquals(await check({}), true);
  assertEquals(await signTwilioRequest(TOKEN, URL_, new URLSearchParams(FORM)), SIGNATURE);
});

Deno.test("anything else does not", async () => {
  assertEquals(await check({ form: { ...FORM, Digits: "1235" } }), false);
  assertEquals(await check({ form: { ...FORM, Extra: "x" } }), false);
  assertEquals(await check({ url: "https://mycompany.com/other" }), false);
  assertEquals(await check({ token: "54321" }), false);
  assertEquals(await check({ token: "" }), false, "no token configured");
  for (const signature of [null, "", "not base64!", "AAAA", SIGNATURE.slice(4)]) {
    assertEquals(await check({ signature }), false, String(signature));
  }
});
