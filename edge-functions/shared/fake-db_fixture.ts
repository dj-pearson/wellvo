/**
 * Test support: answers supabase-js over a stubbed fetch and records the calls.
 *
 * CI runs `deno test` with no permissions and shared/supabase.ts reads its config
 * on import, so load the handler inside `withFakeDb`.
 */

export type Reply = { status: number; body: unknown; headers?: Record<string, string> };
export interface Call {
  method: string;
  /** Table name, or "rpc/<function>". */
  target: string;
  query: URLSearchParams;
  body: unknown;
}

let answer: (call: Call) => Reply;
let calls: Call[] = [];
let answerOther: (url: URL, init: RequestInit) => Response | Promise<Response>;

// One stub for every test: supabase-js keeps the fetch it was created with.
const fakeFetch: typeof fetch = (input, init) => {
  const url = new URL(input instanceof Request ? input.url : String(input));
  if (url.host !== "db.test") return Promise.resolve(answerOther(url, init as RequestInit));
  const { method = "GET", body } = init as { method?: string; body?: string };
  const call: Call = {
    method,
    target: url.pathname.replace("/rest/v1/", ""),
    query: url.searchParams,
    body: body ? JSON.parse(body) : undefined,
  };
  calls.push(call);
  const reply = answer(call);
  return Promise.resolve(
    reply.status === 204 ? new Response(null, reply) : Response.json(reply.body, { status: reply.status, headers: reply.headers }),
  );
};

export async function withFakeDb<T>(
  env: Record<string, string>,
  answers: (call: Call) => Reply,
  run: () => Promise<T>,
  /** Answers requests to anything but the database. */
  other: typeof answerOther = (url) => {
    throw new Error(`unexpected request to ${url.host}`);
  },
): Promise<{ result: T; calls: Call[] }> {
  const realGet = Deno.env.get;
  const realFetch = globalThis.fetch;
  const allEnv: Record<string, string> = {
    SUPABASE_URL: "http://db.test",
    SUPABASE_SERVICE_ROLE_KEY: "test-key",
    ...env,
  };
  answer = answers;
  answerOther = other;
  calls = [];
  Deno.env.get = (name) => allEnv[name];
  globalThis.fetch = fakeFetch;
  try {
    return { result: await run(), calls };
  } finally {
    Deno.env.get = realGet;
    globalThis.fetch = realFetch;
  }
}
