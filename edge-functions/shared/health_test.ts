import { assertEquals } from "std/assert/mod.ts";
import { healthReport } from "./health.ts";

function withEnv<T>(env: Record<string, string>, run: () => T): T {
  const realGet = Deno.env.get;
  Deno.env.get = (name) => env[name];
  try {
    return run();
  } finally {
    Deno.env.get = realGet;
  }
}

Deno.test("health says whether alert emails can be sent", () => {
  const all = { RESEND_API_KEY: "test", EMAIL_FROM: "alerts@example.test", EMAIL_LINK_SECRET: "x" };
  assertEquals(withEnv(all, () => healthReport("abc")), {
    status: "ok",
    service: "dailyok-edge-functions",
    commit: "abc",
    alert_emails: true,
  });
  for (const missing of Object.keys(all)) {
    assertEquals(withEnv({ ...all, [missing]: "" }, () => healthReport(null).alert_emails), false, missing);
  }
});
