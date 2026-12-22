import type { AuthResult } from "./auth.ts";
import { logWarn } from "./logger.ts";

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * Whose subscription this request is allowed to change.
 *
 * Returns the user id, or a Response to send back instead. A caller may only
 * act on their OWN account: app_account_token arrives in the request body, and
 * the subscription routes are not service-role-only (the iOS app calls
 * subscription-webhook directly after a purchase), so an owner's tier, status,
 * expiry and seat limits must not follow whatever UUID the body names
 * (US-EDGE004).
 *
 * Service role stays trusted: server-to-server calls legitimately act for
 * another user. Same shape as the authorization check in
 * process-checkin-response.
 */
export function resolveAuthorizedUserId(
  claimed: string | undefined,
  auth: AuthResult,
  path: string,
): { userId: string } | { response: Response } {
  if (claimed && !UUID_REGEX.test(claimed)) {
    logWarn("Invalid app_account_token format", { path });
    return { response: Response.json({ error: "Invalid app_account_token: must be a valid UUID" }, { status: 400 }) };
  }

  if (!auth.isServiceRole && claimed && claimed.toLowerCase() !== auth.userId?.toLowerCase()) {
    logWarn("Rejected cross-user subscription change", { path, userId: auth.userId });
    return { response: Response.json({ error: "You can only update your own subscription" }, { status: 403 }) };
  }

  const userId = claimed || auth.userId;
  if (!userId) {
    return {
      response: Response.json(
        { error: "Could not identify user. Ensure app_account_token is set." },
        { status: 400 },
      ),
    };
  }

  return { userId };
}
