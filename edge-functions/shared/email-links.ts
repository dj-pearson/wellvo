/**
 * Signed links in emails (TOP-012). The token says what it may do and until
 * when. Whether it was used before is the database's answer, not this file's.
 */

export type EmailCategory = "safety_alerts" | "lifecycle";

export type EmailLink =
  /** `id` is the email_events row. */
  | { action: "acknowledge"; id: string; expiresAt: number }
  /** `id` is the user. */
  | { action: "unsubscribe"; id: string; category: EmailCategory; expiresAt: number };

export type VerifiedLink = { status: "ok"; link: EmailLink } | { status: "expired" } | { status: "invalid" };

/** An alert is stale long before this; the next day has its own. */
export const ACKNOWLEDGE_LINK_MS = 24 * 60 * 60_000;
/** People unsubscribe from old mail. */
export const UNSUBSCRIBE_LINK_MS = 365 * 24 * 60 * 60_000;

function toBase64Url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/** Null unless `text` is exactly what toBase64Url writes. */
function fromBase64Url(text: string): Uint8Array<ArrayBuffer> | null {
  try {
    const bytes = Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
    return toBase64Url(bytes) === text ? bytes : null;
  } catch {
    return null;
  }
}

function key(secret: string): Promise<CryptoKey> {
  return crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign", "verify"],
  );
}

export async function signLink(secret: string, link: EmailLink): Promise<string> {
  const payload = new TextEncoder().encode(JSON.stringify(link));
  const signature = await crypto.subtle.sign("HMAC", await key(secret), payload);
  return `${toBase64Url(payload)}.${toBase64Url(new Uint8Array(signature))}`;
}

export async function verifyLink(
  secret: string,
  token: string,
  action: EmailLink["action"],
  now: number,
): Promise<VerifiedLink> {
  const [payloadText, signatureText, ...rest] = token.split(".");
  const payload = fromBase64Url(payloadText ?? "");
  const signature = fromBase64Url(signatureText ?? "");
  if (!payload || !signature || rest.length > 0) return { status: "invalid" };
  if (!(await crypto.subtle.verify("HMAC", await key(secret), signature, payload))) return { status: "invalid" };
  // Ours from here on: only this server can have signed it.
  const link = JSON.parse(new TextDecoder().decode(payload)) as EmailLink;
  if (link.action !== action) return { status: "invalid" };
  return now < link.expiresAt ? { status: "ok", link } : { status: "expired" };
}

export async function linkUrl(config: { linkSecret: string; linkBaseUrl: string }, link: EmailLink): Promise<string> {
  return `${config.linkBaseUrl}/email/${link.action}?token=${await signLink(config.linkSecret, link)}`;
}
