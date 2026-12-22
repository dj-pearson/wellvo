import { assertEquals } from "std/assert/mod.ts";
import { withFakeDb } from "./fake-db_fixture.ts";

// TOP-022. Error bodies as https://www.twilio.com/docs/usage/twilios-response
// describes them; codes from https://www.twilio.com/docs/api/errors.
const env = { TWILIO_ACCOUNT_SID: "test", TWILIO_AUTH_TOKEN: "test", TWILIO_FROM_NUMBER: "+15005550006" };

async function send(to: string, reply: () => Response) {
  let requests = 0;
  const { result } = await withFakeDb(
    env,
    () => ({ status: 500, body: null }),
    async () => await (await import("./sms.ts")).sendSMS(to, "text"),
    () => {
      requests++;
      return reply();
    },
  );
  return { ...result, requests };
}
const twilio = (status: number, code: number, message: string) => () =>
  Response.json({ code, message, more_info: `https://www.twilio.com/docs/errors/${code}`, status }, { status });

Deno.test("a number Twilio will never text is final", async () => {
  const bad = await send("+15005550001", twilio(400, 21211, "The 'To' number +15005550001 is not a valid phone number."));
  assertEquals([bad.success, bad.final, bad.requests], [false, true, 1]);
  for (const code of [21217, 21265, 21408, 21610, 21612, 21614, 21635]) {
    assertEquals((await send("+15005550009", twilio(400, code, "x"))).final, true, String(code));
  }
});

Deno.test("a number that is not one is final and never reaches Twilio", async () => {
  const { requests, ...result } = await send("12", () => Response.json({ sid: "x" }, { status: 201 }));
  assertEquals([requests, result], [0, { success: false, error: "Invalid phone number", final: true }]);
});

Deno.test("an error that may pass is not final", async () => {
  const passing = [
    twilio(429, 20429, "Too Many Requests"),
    twilio(500, 20500, "Internal Server Error"),
    () => new Response("<html>502</html>", { status: 502 }),
    () => {
      throw new Error("connection reset");
    },
  ];
  for (const reply of passing) {
    const { success, final } = await send("+15005550010", reply);
    assertEquals([success, final ?? false], [false, false]);
  }
});
