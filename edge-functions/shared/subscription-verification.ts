/**
 * Decides whether a subscription request carries a purchase Apple signed, for
 * this user and this product (TOP-007).
 */

import { AppStoreJwsError, verifyAppStoreTransaction } from "./app-store-jws.ts";
import type { AppStoreTransaction, JwsFailure } from "./app-store-jws.ts";

/**
 * log:     requests without a valid transaction are served as before, and logged.
 * enforce: they are rejected. Google Play purchases carry no transaction this
 *          server can check yet (US-EDGE005), so enforce rejects those too.
 */
export type VerificationMode = "log" | "enforce";

/** Throws on anything but the two modes, so a typo cannot pass for "enforce". */
export function parseVerificationMode(raw: string | undefined): VerificationMode {
  const value = raw?.trim() || "log";
  if (value !== "log" && value !== "enforce") {
    throw new Error(`SUBSCRIPTION_VERIFICATION_MODE must be "log" or "enforce", got "${value}"`);
  }
  return value;
}

export function subscriptionVerificationMode(): VerificationMode {
  return parseVerificationMode(Deno.env.get("SUBSCRIPTION_VERIFICATION_MODE"));
}

/** The app whose purchases this server accepts. */
export function appleBundleId(): string {
  return Deno.env.get("APPLE_BUNDLE_ID") || "com.wellvo.ios";
}

export type TransactionCheck =
  | { ok: true; transaction: AppStoreTransaction }
  | { ok: false; reason: JwsFailure | "missing" | "product_mismatch" | "account_mismatch"; detail?: string };

export async function checkSignedTransaction(
  request: { signed_transaction?: unknown; product_id: string; app_account_token?: string },
  userId: string,
  verify: typeof verifyAppStoreTransaction = verifyAppStoreTransaction,
): Promise<TransactionCheck> {
  const jws = request.signed_transaction;
  if (jws === undefined || jws === null || jws === "") return { ok: false, reason: "missing" };
  if (typeof jws !== "string") return { ok: false, reason: "malformed", detail: "not a string" };

  let transaction: AppStoreTransaction;
  try {
    transaction = await verify(jws, { bundleId: appleBundleId() });
  } catch (error) {
    return error instanceof AppStoreJwsError
      ? { ok: false, reason: error.reason, detail: error.message }
      : { ok: false, reason: "malformed", detail: String(error) };
  }

  if (transaction.productId !== request.product_id) return { ok: false, reason: "product_mismatch" };

  // Offer codes and purchases started from the App Store carry no token, and the
  // app then sends none. Those are accepted here; recording the transaction ties
  // it to the first account that presents it.
  const signedToken = transaction.appAccountToken;
  const accountMatches = signedToken ? signedToken === userId.toLowerCase() : !request.app_account_token;
  if (!accountMatches) return { ok: false, reason: "account_mismatch" };

  return { ok: true, transaction };
}
