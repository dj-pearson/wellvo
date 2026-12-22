/**
 * Platform-aware notification dispatcher.
 * Routes push tokens to APNs (iOS) or FCM (Android) based on platform field.
 */

import { supabaseAdmin } from "./supabase.ts";
import { sendPushNotification } from "./apns.ts";
import { sendFCMNotification } from "./fcm.ts";
import { deactivateDeadTokens } from "./push-tokens.ts";
// The payload shapes belong to the modules that send them. This file used to
// redeclare its own APNsPayload with `"interruption-level"?: string`, which is
// wider than the union apns.ts actually accepts — so every call here failed to
// typecheck, and the mismatch was invisible because nothing typechecked
// edge-functions at all (US-EDGE002). One declaration, imported.
import type { APNsPayload } from "./apns.ts";
import type { FCMPayload } from "./fcm.ts";

interface PushToken {
  token: string;
  platform: string;
}

interface NotificationResult {
  success: boolean;
  statusCode: number;
  reason?: string;
}

/**
 * Send notifications to all active tokens for a user, routing by platform.
 * Deactivates invalid/expired tokens automatically.
 */
export async function sendNotificationToUser(
  userId: string,
  apnsPayload: APNsPayload,
  fcmPayload: FCMPayload,
  apnsOptions?: { collapseId?: string; priority?: number }
): Promise<{ sent: number; failed: number; results: NotificationResult[] }> {
  const { data: tokens, error } = await supabaseAdmin
    .from("push_tokens")
    .select("token, platform")
    .eq("user_id", userId)
    .eq("is_active", true);

  if (error || !tokens?.length) {
    return { sent: 0, failed: 0, results: [] };
  }

  const results = await Promise.all(
    tokens.map((t: PushToken) => {
      if (t.platform === "android") {
        return sendFCMNotification(t.token, fcmPayload);
      } else {
        return sendPushNotification(t.token, apnsPayload, apnsOptions);
      }
    })
  );

  await deactivateDeadTokens(tokens, results, userId);

  const sent = results.filter((r) => r.success).length;
  return { sent, failed: results.length - sent, results };
}
