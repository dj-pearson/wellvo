import { assertEquals } from "std/assert/mod.ts";
import { withFakeDb } from "../../shared/fake-db_fixture.ts";

// TOP-022. "I need help" when the only channel is a text that can never arrive.

const env = { TWILIO_ACCOUNT_SID: "test", TWILIO_AUTH_TOKEN: "test", TWILIO_FROM_NUMBER: "+15005550006" };
const RECEIVER = "11111111-1111-4111-8111-111111111111";
const FAMILY = "22222222-2222-4222-8222-222222222222";

async function askForHelp(ownerPhone: string | null) {
  const { error, log, warn, info } = console;
  console.error = console.log = console.warn = console.info = () => {};
  try {
    const { result } = await withFakeDb(
      env,
      ({ method, target, query }) => {
        if (target === "checkins" && method === "POST") return { status: 201, body: { id: "checkin" } };
        if (target === "alerts" && method === "POST") return { status: 201, body: { id: "alert" } };
        if (method !== "GET") return { status: 204, body: null };
        const rows: Record<string, unknown> = {
          family_members: query.get("role") === "eq.viewer" ? [] : { id: "member", role: "receiver", status: "active" },
          families: { owner_id: "owner" },
          users: { display_name: "Rae", timezone: "UTC", phone: ownerPhone },
          receiver_settings: { sms_escalation_enabled: true },
        };
        return { status: 200, body: rows[target] ?? [] };
      },
      async () => {
        const { handleProcessCheckinResponse } = await import("./index.ts");
        const res = await handleProcessCheckinResponse(
          new Request("http://edge.test/process-checkin-response", {
            method: "POST",
            body: JSON.stringify({ receiver_id: RECEIVER, family_id: FAMILY, source: "app", response_type: "need_help" }),
          }),
          { authenticated: true, isServiceRole: false, userId: RECEIVER },
        );
        return { status: res.status, alerted: (await res.json()).alerted };
      },
      () => Response.json({ code: 21211, message: "The 'To' number is not a valid phone number.", status: 400 }, { status: 400 }),
    );
    return result;
  } finally {
    Object.assign(console, { error, log, warn, info });
  }
}

Deno.test("a refused text still answers 503, which builds in the stores show as not sent", async () => {
  assertEquals(await askForHelp("+15005550001"), { status: 503, alerted: false });
});

Deno.test("having no channel at all is accepted, as before", async () => {
  assertEquals(await askForHelp(null), { status: 200, alerted: false });
});
