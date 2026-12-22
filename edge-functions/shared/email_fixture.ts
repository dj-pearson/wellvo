/**
 * Test support: the email tables and Resend, for withFakeDb. Keeps email_events
 * between calls, so a retry finds what the first attempt left.
 */

import type { Call, Reply } from "./fake-db_fixture.ts";

export const EMAIL_ENV = {
  RESEND_API_KEY: "test",
  EMAIL_FROM: "Daily OK <alerts@example.test>",
  EMAIL_LINK_SECRET: "made-up-for-this-test",
  EMAIL_LINK_BASE_URL: "https://edge.test/",
};

export interface SentEmail {
  key: string;
  authorization: string;
  // deno-lint-ignore no-explicit-any
  body: any;
}

export function fakeEmail() {
  const events: Record<string, unknown>[] = [];
  const requests: SentEmail[] = [];
  const state = {
    events,
    /** Every request to the provider, accepted or not. */
    requests,
    /** Confirmed, opted-in addresses by user id. */
    addresses: { owner: "owner@example.test" } as Record<string, string>,
    /** What the provider answers. */
    provider: (): Response => Response.json({ id: "message" }),
    /** Set to fail the lookup, or the insert of an event. */
    lookup: null as Reply | null,
    insert: null as Reply | null,

    /** Undefined for calls that are not about email. */
    db({ method, target, query, body }: Call): Reply | undefined {
      if (target === "rpc/email_address_for") {
        const { p_user_id } = body as { p_user_id: string };
        return state.lookup ?? { status: 200, body: state.addresses[p_user_id] ?? null };
      }
      if (target !== "email_events") return undefined;
      const row = body as Record<string, unknown>;
      if (method === "POST") {
        if (state.insert) return state.insert;
        if (events.some((e) => e.dedupe_key === row.dedupe_key)) {
          return { status: 409, body: { code: "23505", message: "duplicate key" } };
        }
        const event = { id: `event-${events.length + 1}`, created_at: "2026-01-01T00:00:00Z", status: "sending", ...row };
        events.push(event);
        return { status: 201, body: event };
      }
      if (method === "PATCH") {
        const event = events.find((e) => `eq.${e.id}` === query.get("id") && `neq.${e.status}` !== query.get("status"));
        if (event) Object.assign(event, row);
        return { status: 204, body: null };
      }
      return { status: 200, body: events.find((e) => `eq.${e.dedupe_key}` === query.get("dedupe_key")) };
    },

    http(_url: URL, init: RequestInit): Response {
      const headers = new Headers(init.headers);
      requests.push({
        key: headers.get("Idempotency-Key") ?? "",
        authorization: headers.get("Authorization") ?? "",
        body: JSON.parse(String(init.body)),
      });
      return state.provider();
    },
  };
  return state;
}

/** Runs quietly: these tests make the server log errors on purpose. */
export async function quietly<T>(run: () => Promise<T>): Promise<T> {
  const { error, log, warn, info } = console;
  console.error = console.log = console.warn = console.info = () => {};
  try {
    return await run();
  } finally {
    Object.assign(console, { error, log, warn, info });
  }
}
