import { assertEquals } from "std/assert/mod.ts";
import { signLink, verifyLink } from "./email-links.ts";
import type { EmailLink } from "./email-links.ts";

const SECRET = "made-up-for-this-test";
const NOW = Date.parse("2026-01-01T00:00:00Z");
const link: EmailLink = { action: "acknowledge", id: "event", expiresAt: NOW + 1000 };
const status = async (token: string, now = NOW, secret = SECRET) =>
  (await verifyLink(secret, token, "acknowledge", now)).status;

Deno.test("a link works until it expires", async () => {
  const token = await signLink(SECRET, link);
  assertEquals(await verifyLink(SECRET, token, "acknowledge", NOW + 999), { status: "ok", link });
  assertEquals(await status(token, NOW + 1000), "expired");
});

Deno.test("changing any character of a link breaks it", async () => {
  const token = await signLink(SECRET, link);
  for (let i = 0; i < token.length; i++) {
    const other = token[i] === "A" ? "B" : "A";
    assertEquals(await status(token.slice(0, i) + other + token.slice(i + 1)), "invalid", `character ${i}`);
  }
});

Deno.test("a payload with a later expiry or another id needs its own signature", async () => {
  const [, signature] = (await signLink(SECRET, link)).split(".");
  for (const changed of [{ ...link, expiresAt: NOW + 9e9 }, { ...link, id: "other" }]) {
    const [payload] = (await signLink(SECRET, changed)).split(".");
    assertEquals(await status(`${payload}.${signature}`), "invalid");
  }
});

Deno.test("another secret, another action and junk are refused", async () => {
  const token = await signLink(SECRET, link);
  assertEquals(await status(token, NOW, "another"), "invalid");
  assertEquals((await verifyLink(SECRET, token, "unsubscribe", NOW)).status, "invalid");
  for (const junk of ["", ".", "a", "a.b", `${token}.x`, `${token}=`, "\u00e9.\u00e9"]) {
    assertEquals(await status(junk), "invalid", junk);
  }
});
