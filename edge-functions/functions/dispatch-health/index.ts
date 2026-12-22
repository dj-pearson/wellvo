import { supabaseAdmin } from "../../shared/supabase.ts";
import { logError } from "../../shared/logger.ts";
import { type DispatchMeasurement, dispatchHealthReader } from "../../shared/dispatch-health.ts";

/** Null when the database did not answer or migration 00060 has not run. */
export async function readDispatchMeasurement(): Promise<DispatchMeasurement | null> {
  const { data, error } = await supabaseAdmin
    .rpc("dispatch_health")
    // Shorter than the probe's own timeout, so it gets our 503.
    .abortSignal(AbortSignal.timeout(8_000));
  if (error) {
    logError("Could not read dispatch health", error.message, { path: "/health/dispatch" });
    return null;
  }
  return (data as DispatchMeasurement[] | null)?.[0] ?? null;
}

export const dispatchHealth = dispatchHealthReader(readDispatchMeasurement);
