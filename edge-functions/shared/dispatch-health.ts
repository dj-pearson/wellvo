/**
 * GET /health/dispatch: are check-in prompts and escalations still going out?
 *
 * Unauthenticated, so the answer holds totals only: never a family, a person or
 * an error text. The numbers come from dispatch_health() (migration 00060).
 */

export const MAX_TICK_AGE_SECONDS = 10 * 60;
export const MIN_SUCCESS_RATIO = 0.95;
// Anyone can call this; reuse one reading so they cannot load the database.
const REUSE_MS = 15_000;

/** One row of dispatch_health(). */
export interface DispatchMeasurement {
  /** Null until both jobs have run at least once. */
  tick_age_seconds: number | null;
  delivered: number;
  undelivered: number;
}

export interface DispatchHealth {
  /**
   * ok        both jobs ran in the last 10 minutes and at least 95% got through
   * stale     a job has not run for more than 10 minutes
   * degraded  under 95% of the last hour's sends got through
   * unknown   no ticks, no reading, or nothing sent in the last hour
   */
  status: "ok" | "stale" | "degraded" | "unknown";
  newest_tick_age_seconds: number | null;
  outbox_success_ratio_last_hour: number | null;
}

/**
 * `measurement` is null when it could not be read. That and "no ticks" are 503:
 * a skipped migration caused the 2026 outage and looks exactly like this. A
 * quiet hour with fresh ticks is also "unknown", but 200, because the jobs are
 * known to be running and an alarm every night would soon be ignored.
 */
export function evaluateDispatchHealth(
  measurement: DispatchMeasurement | null,
): { httpStatus: 200 | 503; body: DispatchHealth } {
  const age = count(measurement?.tick_age_seconds);
  const delivered = count(measurement?.delivered);
  const undelivered = count(measurement?.undelivered);
  const total = delivered === null || undelivered === null ? null : delivered + undelivered;
  const ratio = total ? delivered! / total : null;

  const answer = (httpStatus: 200 | 503, status: DispatchHealth["status"]) => ({
    httpStatus,
    body: {
      status,
      newest_tick_age_seconds: age === null ? null : Math.floor(age),
      // Rounded down, so a ratio just under the limit never prints as the limit.
      outbox_success_ratio_last_hour: ratio === null ? null : Math.floor(ratio * 1000) / 1000,
    },
  });

  if (age === null) return answer(503, "unknown");
  if (age > MAX_TICK_AGE_SECONDS) return answer(503, "stale");
  if (total === null) return answer(503, "unknown");
  if (ratio === null) return answer(200, "unknown");
  return ratio < MIN_SUCCESS_RATIO ? answer(503, "degraded") : answer(200, "ok");
}

/** Anything that is not a number is "not measured", never 0. */
function count(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

export function dispatchHealthReader(
  read: () => Promise<DispatchMeasurement | null>,
  now: () => number = Date.now,
): () => Promise<ReturnType<typeof evaluateDispatchHealth>> {
  let last: { at: number; answer: ReturnType<typeof read> } | undefined;
  return async () => {
    if (!last || now() - last.at >= REUSE_MS) {
      // A reading that throws is no reading.
      last = { at: now(), answer: read().catch(() => null) };
    }
    return evaluateDispatchHealth(await last.answer);
  };
}
