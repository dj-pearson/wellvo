/**
 * X-Twilio-Signature (https://www.twilio.com/docs/usage/webhooks/webhooks-security):
 * base64(HMAC-SHA1(auth token, URL + every form field name and value, sorted by name)).
 */

function hmacKey(authToken: string): Promise<CryptoKey> {
  return crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(authToken),
    { name: "HMAC", hash: "SHA-1" },
    false,
    ["sign", "verify"],
  );
}

function signedBytes(url: string, form: URLSearchParams): Uint8Array<ArrayBuffer> {
  const fields = [...form].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return new TextEncoder().encode(url + fields.map(([name, value]) => name + value).join(""));
}

export async function signTwilioRequest(authToken: string, url: string, form: URLSearchParams): Promise<string> {
  const mac = await crypto.subtle.sign("HMAC", await hmacKey(authToken), signedBytes(url, form));
  return btoa(String.fromCharCode(...new Uint8Array(mac)));
}

/** `url` is the address Twilio was given, not what this server sees behind its proxy. */
export async function isSignedByTwilio(
  authToken: string,
  url: string,
  form: URLSearchParams,
  signature: string | null,
): Promise<boolean> {
  if (!authToken || !signature) return false;
  let mac: Uint8Array<ArrayBuffer>;
  try {
    mac = Uint8Array.from(atob(signature), (c) => c.charCodeAt(0));
  } catch {
    return false;
  }
  // verify() compares in constant time.
  return await crypto.subtle.verify("HMAC", await hmacKey(authToken), mac, signedBytes(url, form));
}
