/** Retire push tokens the provider says are dead. The rule is isDeadToken. */

import { supabaseAdmin } from "./supabase.ts";
import { isDeadToken } from "./alert-fanout.ts";
import type { PushToken, SendResult } from "./alert-fanout.ts";
import { logInfo, logWarn } from "./logger.ts";

/** Never throws: housekeeping must not cost anyone a check-in or an alert. */
export async function deactivatePushToken(token: PushToken, userId: string): Promise<void> {
  const fields = { userId, platform: token.platform };
  try {
    const { error } = await supabaseAdmin
      .from("push_tokens")
      .update({ is_active: false })
      .eq("token", token.token);
    if (error) throw new Error(error.message);
    logInfo("Deactivated invalid push token", fields);
  } catch (error) {
    logWarn("Could not deactivate invalid push token", {
      ...fields,
      error: error instanceof Error ? error.message : String(error),
    });
  }
}

/** `results[i]` is what sending to `tokens[i]` returned. */
export async function deactivateDeadTokens(
  tokens: PushToken[],
  results: SendResult[],
  userId: string,
): Promise<void> {
  for (let i = 0; i < results.length; i++) {
    if (isDeadToken(results[i])) await deactivatePushToken(tokens[i], userId);
  }
}
