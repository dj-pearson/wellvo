import { assertEquals } from "std/assert/mod.ts";
import { withFakeDb } from "./fake-db_fixture.ts";
import type { Reply } from "./fake-db_fixture.ts";
import { quietly } from "./email_fixture.ts";

// TOP-015. Every text goes through sendSMS, alerts to owners and viewers included.
const env = { TWILIO_ACCOUNT_SID: "test", TWILIO_AUTH_TOKEN: "test", TWILIO_FROM_NUMBER: "+15005550006" };

async function send(to: string, lookup: () => Reply) {
  let requests = 0;
  const { result, calls } = await quietly(() =>
    withFakeDb(env, lookup, async () => await (await import("./sms.ts")).sendSMS(to, "text"), () => {
      requests++;
      return Response.json({ sid: "x" }, { status: 201 });
    })
  );
  return { result, requests, asked: calls.map((c) => [c.target, c.query.get("phone"), c.query.get("opted_in_at")]) };
}

Deno.test("a number that replied STOP is not texted, and is a final failure", async () => {
  // As typed by hand: the record holds +15005550010.
  const { result, requests, asked } = await send("(500) 555-0010", () => ({ status: 200, body: [{ phone: "+15005550010" }] }));
  assertEquals([requests, result], [0, { success: false, error: "The recipient replied STOP", final: true, code: 21610 }]);
  assertEquals(asked, [["sms_opt_outs", "eq.+15005550010", "is.null"]]);
});

Deno.test("nobody else is held back: not after START, not before 00064, not when the database is down", async () => {
  const lookups: Reply[] = [
    { status: 200, body: [] },
    { status: 404, body: { code: "PGRST205", message: "Could not find the table" } },
    { status: 503, body: { message: "starting up" } },
  ];
  for (const reply of lookups) {
    const { result, requests } = await send("+15005550010", () => reply);
    assertEquals([requests, result], [1, { success: true, sid: "x" }]);
  }
});
