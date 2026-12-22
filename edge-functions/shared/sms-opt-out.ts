/**
 * Numbers that replied STOP (TOP-015, migration 00064). shared/sms.ts asks before
 * every text. Not behind the text check-in flag: an opt-out outlives the feature.
 */

import { supabaseAdmin } from "./supabase.ts";
import { logWarn } from "./logger.ts";

const LOOKUP_TIMEOUT_MS = 2_000;

/** "No such table or function": 00064 has not run, so nobody has opted out through us. */
export function isNotMigrated(error: { code?: string } | null): boolean {
  return ["42P01", "42883", "PGRST202", "PGRST205"].includes(error?.code ?? "");
}

/**
 * `phone` in E.164. False when it cannot be read: this must not hold back an alert,
 * and Twilio keeps its own list of STOPs and refuses those numbers itself (21610).
 */
export async function hasOptedOut(phone: string): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const timeout = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new Error("timed out")), LOOKUP_TIMEOUT_MS);
    });
    const { data, error } = await Promise.race([
      supabaseAdmin.from("sms_opt_outs").select("phone").eq("phone", phone).is("opted_in_at", null).limit(1),
      timeout,
    ]);
    if (error && !isNotMigrated(error)) logWarn("Could not check for a STOP, sending", { error: error.message });
    return !error && (data ?? []).some((row: { phone: string }) => row.phone === phone);
  } catch (error) {
    logWarn("Could not check for a STOP, sending", { error: String(error) });
    return false;
  } finally {
    clearTimeout(timer);
  }
}
