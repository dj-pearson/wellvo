import { assertEquals } from "std/assert/mod.ts";
import { withFakeDb } from "./fake-db_fixture.ts";

// Its own file: sms.ts reads its config once, on import.
Deno.test("no Twilio credentials is final", async () => {
  const { warn } = console;
  console.warn = () => {};
  try {
    const { result } = await withFakeDb(
      {},
      () => ({ status: 500, body: null }),
      async () => await (await import("./sms.ts")).sendSMS("+15005550010", "text"),
    );
    assertEquals(result, { success: false, error: "Twilio not configured", final: true });
  } finally {
    console.warn = warn;
  }
});
