import { AppStoreJwsError, verifyAppStoreNotification } from "../../shared/app-store-jws.ts";
import type { AppStoreNotification } from "../../shared/app-store-jws.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { logError, logInfo, logWarn } from "../../shared/logger.ts";
import { supabaseAdmin } from "../../shared/supabase.ts";
import { TIER_MAP } from "../../shared/subscription-products.ts";
import { appleBundleId } from "../../shared/subscription-verification.ts";

const PATH = "/app-store-notifications";

// Ours run to about 20 KB. server.ts limits the declared length; anyone can call
// this route, so the actual length is limited too.
const MAX_BODY_BYTES = 100 * 1024;

/**
 * App Store Server Notifications V2. Apple's signature on the payload is the only
 * authentication (server.ts lets this route past the JWT check), so nothing is
 * read or written before it has been verified.
 *
 * Any answer but a 2xx makes Apple send the notification again: 1, 12, 24, 48 and
 * 72 hours after the previous attempt in production, never in the sandbox.
 *
 * `verify` is a parameter so tests can trust a locally generated root.
 */
export async function handleAppStoreNotifications(
  req: Request,
  _auth: AuthResult,
  verify: typeof verifyAppStoreNotification = verifyAppStoreNotification,
): Promise<Response> {
  if (req.method !== "POST") return Response.json({ error: "Method not allowed" }, { status: 405 });

  let notification: AppStoreNotification;
  try {
    notification = await verify(await readSignedPayload(req), { bundleId: appleBundleId() });
  } catch (error) {
    logWarn("Refused an App Store notification", {
      path: PATH,
      reason: error instanceof AppStoreJwsError ? error.message : String(error),
    });
    return Response.json({ error: "Unauthorized" }, { status: 401 });
  }

  const { transaction } = notification;
  const plan = transaction && TIER_MAP[transaction.productId];
  const context = {
    path: PATH,
    notificationUUID: notification.notificationUUID,
    type: notification.notificationType,
    subtype: notification.subtype,
    environment: notification.environment,
    productId: transaction?.productId,
  };

  // Stores and applies it in one database transaction (migration 00059).
  const { data: outcome, error } = await supabaseAdmin.rpc("apply_app_store_notification", {
    p_notification_uuid: notification.notificationUUID,
    p_type: notification.notificationType,
    p_signed_at: notification.signedDate.toISOString(),
    p_subtype: notification.subtype ?? null,
    p_environment: transaction?.environment ?? notification.environment ?? null,
    p_account_token: transaction?.appAccountToken ?? null,
    p_original_transaction_id: transaction?.originalTransactionId ?? null,
    p_transaction_id: transaction?.transactionId ?? null,
    p_product_id: transaction?.productId ?? null,
    p_purchased_at: transaction?.purchaseDate.toISOString() ?? null,
    p_transaction_signed_at: transaction?.signedDate.toISOString() ?? null,
    p_expires_at: transaction?.expiresDate?.toISOString() ?? null,
    p_ends_at: transaction?.endsAt?.toISOString() ?? null,
    p_grace_until: notification.gracePeriodExpiresDate?.toISOString() ?? null,
    p_tier: plan?.tier ?? null,
    p_max_receivers: plan?.maxReceivers ?? null,
    p_max_viewers: plan?.maxViewers ?? null,
  });
  if (error) {
    // Also the case while this build runs ahead of migration 00059.
    logError("Could not apply App Store notification, Apple will send it again", new Error(error.message), context);
    return Response.json({ error: "Try again later" }, { status: 503 });
  }

  if (outcome === "unknown_product") {
    logError("App Store notification for a product this server does not know", new Error(outcome), context);
  } else {
    logInfo("App Store notification", { ...context, outcome });
  }
  return Response.json({ success: true });
}

/** Throws when the body is not one of Apple's. */
async function readSignedPayload(req: Request): Promise<string> {
  const chunks: Uint8Array[] = [];
  let size = 0;
  for await (const chunk of req.body ?? []) {
    size += chunk.length;
    if (size > MAX_BODY_BYTES) throw new Error("body too large");
    chunks.push(chunk);
  }
  const { signedPayload } = JSON.parse(await new Blob(chunks as BlobPart[]).text()) ?? {};
  if (typeof signedPayload !== "string") throw new Error("no signedPayload");
  return signedPayload;
}
