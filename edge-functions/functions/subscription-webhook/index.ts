import { supabaseAdmin } from "../../shared/supabase.ts";
import { logError, logWarn } from "../../shared/logger.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { resolveAuthorizedUserId } from "../../shared/subscription-auth.ts";
import { checkSignedTransaction, subscriptionVerificationMode } from "../../shared/subscription-verification.ts";
import type { AppStoreTransaction, verifyAppStoreTransaction } from "../../shared/app-store-jws.ts";

const PATH = "/subscription-webhook";

interface SubscriptionUpdate {
  product_id: string;
  transaction_id: string;
  original_id: string;
  expiration_date?: string;
  app_account_token?: string; // UUID linking to Supabase user
  signed_transaction?: string; // StoreKit 2 jwsRepresentation; builds before TOP-007 omit it
}

// Product ID → tier + seat limits.
//
// Two product-ID namespaces are recognized:
//   - `net.wellvo.*`  — the iOS App Store Connect source of truth (bundle id
//     com.wellvo.ios). iOS `SubscriptionService.ProductIDs` sends these.
//   - `net.dailyok.*` — the original namespace still registered for Android
//     Google Play (`SubscriptionService.PRODUCT_IDS`) and any historical/
//     sandbox iOS purchase.
//
// Per CLAUDE.md §E we never stop recognizing a product ID a subscriber may
// still hold, so BOTH namespaces map to the same tiers. iOS purchases were
// 400ing ("Unknown product_id") because only the dailyok namespace was known.
// FOLLOW-UP: unify on a single namespace once Google Play products are
// re-registered under net.wellvo.* (requires Play Console work).
const CAREGIVER = { tier: "caregiver", maxReceivers: 1, maxViewers: 3 };
const FAMILY = { tier: "family", maxReceivers: 3, maxViewers: 5 };
const FAMILY_PLUS = { tier: "family_plus", maxReceivers: 6, maxViewers: 10 };

const TIER_MAP: Record<string, { tier: string; maxReceivers: number; maxViewers: number }> = {
  // iOS / App Store Connect (source of truth)
  "net.wellvo.caregiver.monthly": CAREGIVER,
  "net.wellvo.caregiver.yearly": CAREGIVER,
  "net.wellvo.family.monthly": FAMILY,
  "net.wellvo.family.yearly": FAMILY,
  "net.wellvo.familyplus.monthly": FAMILY_PLUS,
  "net.wellvo.familyplus.yearly": FAMILY_PLUS,
  // Android / Google Play + historical iOS sandbox
  "net.dailyok.caregiver.monthly": CAREGIVER,
  "net.dailyok.caregiver.yearly": CAREGIVER,
  "net.dailyok.family.monthly": FAMILY,
  "net.dailyok.family.yearly": FAMILY,
  "net.dailyok.familyplus.monthly": FAMILY_PLUS,
  "net.dailyok.familyplus.yearly": FAMILY_PLUS,
};

// Add-on product IDs, both namespaces.
const ADDON_RECEIVER_IDS = new Set(["net.wellvo.addon.receiver", "net.dailyok.addon.receiver"]);
const ADDON_VIEWER_IDS = new Set(["net.wellvo.addon.viewer", "net.dailyok.addon.viewer"]);

function isAddon(productId: string): boolean {
  return ADDON_RECEIVER_IDS.has(productId) || ADDON_VIEWER_IDS.has(productId);
}

/** `verify` is a parameter so tests can trust a locally generated root. */
export async function handleSubscriptionWebhook(
  req: Request,
  auth: AuthResult,
  verify?: typeof verifyAppStoreTransaction,
): Promise<Response> {
  const body: SubscriptionUpdate = await req.json();
  const { product_id, app_account_token } = body;

  const tierInfo = TIER_MAP[product_id];
  if (!tierInfo && !isAddon(product_id)) {
    return new Response(
      JSON.stringify({ error: "Unknown product_id" }),
      { status: 400, headers: { "Content-Type": "application/json" } }
    );
  }

  // Identify the user — prefer appAccountToken (linked at purchase time),
  // fall back to the authenticated user ID from the JWT. Authorization for
  // that choice lives in resolveAuthorizedUserId.
  const resolved = resolveAuthorizedUserId(app_account_token, auth, PATH);
  if ("response" in resolved) return resolved.response;
  let userId = resolved.userId;

  const enforce = subscriptionVerificationMode() === "enforce";
  const check = await checkSignedTransaction(body, userId, verify);
  if (!check.ok) {
    logWarn("Subscription request without a valid App Store transaction", {
      path: PATH,
      userId,
      productId: product_id,
      reason: check.reason,
      detail: check.detail,
      rejected: enforce,
      appPlatform: req.headers.get("X-App-Platform"),
      appVersion: req.headers.get("X-App-Version"),
    });
    if (enforce) return rejection(403, "This purchase could not be verified");
  }
  const purchase = check.ok ? await recordPurchase(check.transaction, userId, enforce) : null;
  if (purchase instanceof Response) return purchase;

  if (!tierInfo) return handleAddon(product_id, userId, purchase);

  if (app_account_token) {
    // The appAccountToken is the Supabase user UUID set during purchase.
    const { data: user } = await supabaseAdmin
      .from("users")
      .select("id")
      .eq("id", app_account_token)
      .single();

    if (!user) {
      logWarn("app_account_token user not found", { path: "/subscription-webhook" });
      return new Response(
        JSON.stringify({ error: "No user found for the provided app_account_token" }),
        { status: 400, headers: { "Content-Type": "application/json" } }
      );
    }

    userId = user.id;
  }


  // Verify the user owns a family
  const { data: family } = await supabaseAdmin
    .from("families")
    .select("id")
    .eq("owner_id", userId)
    .single();

  if (!family) {
    return new Response(
      JSON.stringify({ error: "No family found for this user" }),
      { status: 404, headers: { "Content-Type": "application/json" } }
    );
  }

  if (purchase?.superseded) {
    return Response.json({ success: true, tier: tierInfo.tier });
  }

  // A plan change rewrites the seat limits, so paid extra seats are added back.
  const extra = extraSeats(tierInfo.tier, purchase?.activeAddons ?? []);

  // Update the family subscription
  const { error } = await supabaseAdmin
    .from("families")
    .update({
      subscription_tier: tierInfo.tier,
      subscription_status: "active",
      subscription_expires_at: check.ok
        ? check.transaction.endsAt?.toISOString() ?? null
        : body.expiration_date || null,
      max_receivers: tierInfo.maxReceivers + extra.receivers,
      max_viewers: tierInfo.maxViewers + extra.viewers,
    })
    .eq("id", family.id);

  if (error) {
    return new Response(
      JSON.stringify({ error: "Failed to update subscription" }),
      { status: 500, headers: { "Content-Type": "application/json" } }
    );
  }

  return new Response(
    JSON.stringify({ success: true, tier: tierInfo.tier }),
    { headers: { "Content-Type": "application/json" } }
  );
}

function rejection(status: number, error: string): Response {
  return Response.json({ error }, { status });
}

interface RecordedPurchase {
  /** A newer transaction of the same subscription was already applied. */
  superseded: boolean;
  /** Product ids of the user's unexpired add-ons. */
  activeAddons: string[];
}

/**
 * Ties the purchase to this user (migration 00058). Returns null when that did
 * not work and the request is to be served anyway (log mode), or the Response to
 * send back instead.
 */
async function recordPurchase(
  transaction: AppStoreTransaction,
  userId: string,
  enforce: boolean,
): Promise<RecordedPurchase | Response | null> {
  const context = { path: PATH, userId, productId: transaction.productId, environment: transaction.environment };

  const { data, error } = await supabaseAdmin.rpc("record_app_store_transaction", {
    p_user_id: userId,
    p_original_transaction_id: transaction.originalTransactionId,
    p_transaction_id: transaction.transactionId,
    p_product_id: transaction.productId,
    p_environment: transaction.environment,
    p_purchased_at: transaction.purchaseDate.toISOString(),
    p_signed_at: transaction.signedDate.toISOString(),
    p_ends_at: transaction.endsAt?.toISOString() ?? null,
  });
  if (error) {
    // Also the case while this build runs ahead of migration 00058.
    logError("Could not record App Store transaction", new Error(error.message), { ...context, rejected: enforce });
    // 503, not a 4xx: the app keeps the transaction and sends it again.
    return enforce ? rejection(503, "Could not verify this purchase right now") : null;
  }

  const superseded = data.outcome === "superseded";
  const reason = data.outcome === "other_account"
    ? "other_account"
    : !superseded && transaction.endsAt && transaction.endsAt <= new Date()
    ? "ended"
    : null;
  if (reason) {
    logWarn("App Store transaction does not entitle this user", { ...context, reason, rejected: enforce });
    if (enforce) {
      return reason === "ended"
        ? rejection(422, "This subscription has ended")
        : rejection(409, "This purchase is already in use by another account");
    }
    if (reason === "other_account") return null;
  }
  return { superseded, activeAddons: data.active_addons };
}

/** Add-on seats apply to the Family tiers only, as in increment_max_receivers. */
function extraSeats(tier: string, activeAddons: string[]): { receivers: number; viewers: number } {
  const addons = tier === FAMILY.tier || tier === FAMILY_PLUS.tier ? activeAddons : [];
  return {
    receivers: addons.filter((id) => ADDON_RECEIVER_IDS.has(id)).length,
    viewers: addons.filter((id) => ADDON_VIEWER_IDS.has(id)).length,
  };
}

async function handleAddon(
  productId: string,
  userId: string,
  purchase: RecordedPurchase | null,
): Promise<Response> {
  const addon = ADDON_RECEIVER_IDS.has(productId) ? "receiver" : "viewer";
  const error = purchase
    ? await setSeats(userId, purchase.activeAddons)
    : (await supabaseAdmin.rpc(`increment_max_${addon}s`, { p_owner_id: userId })).error;

  if (error) {
    return new Response(
      JSON.stringify({ error: `Failed to add ${addon} slot` }),
      { status: 500, headers: { "Content-Type": "application/json" } }
    );
  }

  return new Response(
    JSON.stringify({ success: true, addon }),
    { headers: { "Content-Type": "application/json" } }
  );
}

/**
 * Sets the seat limits from the plan and the recorded add-ons. The app sends
 * every add-on again on each launch, so a verified one is counted, not added.
 */
async function setSeats(userId: string, activeAddons: string[]): Promise<unknown> {
  const { data: family, error } = await supabaseAdmin
    .from("families")
    .select("id, subscription_tier")
    .eq("owner_id", userId)
    .maybeSingle();
  if (error) return error;

  const plan = [FAMILY, FAMILY_PLUS].find(({ tier }) => tier === family?.subscription_tier);
  if (!family || !plan) return null;

  const extra = extraSeats(plan.tier, activeAddons);
  const { error: updateError } = await supabaseAdmin
    .from("families")
    .update({
      max_receivers: plan.maxReceivers + extra.receivers,
      max_viewers: plan.maxViewers + extra.viewers,
    })
    .eq("id", family.id)
    // A plan change in between has already set the limits for the new plan.
    .eq("subscription_tier", plan.tier);
  return updateError;
}
