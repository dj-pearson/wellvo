import { assertEquals } from "std/assert/mod.ts";
import { type Reply, withFakeDb } from "../../shared/fake-db_fixture.ts";

const read = (reply: Reply) =>
  withFakeDb({}, () => reply, async () => {
    const { readDispatchMeasurement } = await import("./index.ts");
    return await readDispatchMeasurement();
  });

Deno.test("reads the one row dispatch_health() returns", async () => {
  const row = { tick_age_seconds: 12.5, delivered: 3, undelivered: 0 };
  const { result, calls } = await read({ status: 200, body: [row] });
  assertEquals(result, row);
  assertEquals(calls.map((c) => c.target), ["rpc/dispatch_health"]);
});

Deno.test("before migration 00060 there is no reading, not a healthy one", async () => {
  const { result } = await read({ status: 404, body: { code: "PGRST202", message: "Could not find the function" } });
  assertEquals(result, null);
});
