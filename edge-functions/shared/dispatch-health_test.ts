import { assertEquals } from "std/assert/mod.ts";
import { type DispatchMeasurement, dispatchHealthReader, evaluateDispatchHealth } from "./dispatch-health.ts";

const judge = (m: Partial<DispatchMeasurement>) => {
  const { httpStatus, body } = evaluateDispatchHealth({ tick_age_seconds: 30, delivered: 100, undelivered: 0, ...m });
  return `${httpStatus} ${body.status}`;
};

Deno.test("a recent tick and good delivery is ok, with the numbers", () => {
  assertEquals(evaluateDispatchHealth({ tick_age_seconds: 42.7, delivered: 199, undelivered: 1 }), {
    httpStatus: 200,
    body: { status: "ok", newest_tick_age_seconds: 42, outbox_success_ratio_last_hour: 0.995 },
  });
});

Deno.test("a tick older than 10 minutes is stale", () => {
  assertEquals(judge({ tick_age_seconds: 600 }), "200 ok");
  assertEquals(judge({ tick_age_seconds: 600.5 }), "503 stale");
  // Also when there is nothing to judge delivery by.
  assertEquals(judge({ tick_age_seconds: 601, delivered: 0 }), "503 stale");
});

Deno.test("under 95 percent delivered is degraded", () => {
  assertEquals(judge({ delivered: 95, undelivered: 5 }), "200 ok");
  assertEquals(judge({ delivered: 94, undelivered: 6 }), "503 degraded");
  assertEquals(judge({ delivered: 0, undelivered: 1 }), "503 degraded");
});

Deno.test("a ratio just under the limit is not printed as the limit", () => {
  const { httpStatus, body } = evaluateDispatchHealth({ tick_age_seconds: 1, delivered: 9499, undelivered: 501 });
  assertEquals([httpStatus, body.outbox_success_ratio_last_hour], [503, 0.949]);
});

Deno.test("no data is unknown, never ok", () => {
  const nothing = { status: "unknown", newest_tick_age_seconds: null, outbox_success_ratio_last_hour: null } as const;
  assertEquals(evaluateDispatchHealth(null), { httpStatus: 503, body: nothing });
  assertEquals(evaluateDispatchHealth({} as DispatchMeasurement), { httpStatus: 503, body: nothing });
  // Ticks are missing although sends succeed: dispatch itself is unmeasured.
  assertEquals(judge({ tick_age_seconds: null }), "503 unknown");
  assertEquals(judge({ delivered: undefined }), "503 unknown");
});

Deno.test("a quiet hour with fresh ticks is unknown, but no alarm", () => {
  assertEquals(evaluateDispatchHealth({ tick_age_seconds: 30, delivered: 0, undelivered: 0 }), {
    httpStatus: 200,
    body: { status: "unknown", newest_tick_age_seconds: 30, outbox_success_ratio_last_hour: null },
  });
});

Deno.test("callers within 15 seconds share one reading, later ones get a new one", async () => {
  let clock = 0;
  let reads = 0;
  const health = dispatchHealthReader(() => {
    reads++;
    return Promise.resolve({ tick_age_seconds: reads === 1 ? 1 : 999, delivered: 1, undelivered: 0 });
  }, () => clock);
  assertEquals((await Promise.all([health(), health()])).map((h) => h.body.status), ["ok", "ok"]);
  clock = 14_999;
  await health();
  assertEquals(reads, 1);
  clock = 15_000;
  assertEquals((await health()).body.status, "stale");
  assertEquals(reads, 2);
});

Deno.test("a reading that throws is unknown", async () => {
  const health = dispatchHealthReader(() => Promise.reject(new Error("connection refused to 10.0.0.1")));
  const { httpStatus, body } = await health();
  assertEquals(httpStatus, 503);
  assertEquals(body, { status: "unknown", newest_tick_age_seconds: null, outbox_success_ratio_last_hour: null });
});
