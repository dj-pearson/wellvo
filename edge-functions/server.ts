/**
 * Daily OK Edge Functions Server
 *
 * A lightweight HTTP server that routes requests to individual edge functions.
 * Runs as a Docker container alongside self-hosted Supabase on Coolify.
 */

// =============================================================================
// Environment variable validation — fail fast on misconfiguration
// =============================================================================
const REQUIRED_ENV_VARS = ["SUPABASE_URL", "SUPABASE_SERVICE_ROLE_KEY", "JWT_SECRET"] as const;

for (const varName of REQUIRED_ENV_VARS) {
  const value = Deno.env.get(varName);
  if (!value || value.trim() === "") {
    console.error(`FATAL: Required environment variable ${varName} is missing or empty. Server cannot start.`);
    Deno.exit(1);
  }
}

// Decides whether an unverified purchase is granted, so a typo must not be
// silently read as either mode.
try {
  subscriptionVerificationMode();
} catch (error) {
  console.error(`FATAL: ${(error as Error).message}. Server cannot start.`);
  Deno.exit(1);
}

const PORT = parseInt(Deno.env.get("PORT") || "9000"); // Optional, defaults to 9000

// Import auth
import { verifyRequest, type AuthResult } from "./shared/auth.ts";
import { checkRateLimit, checkServiceRoleRateLimit, PG_CRON_ROUTES } from "./shared/rate-limiter.ts";
import { logInfo, logError, withRequestLogging } from "./shared/logger.ts";
import { buildCommit } from "./shared/build-commit.ts";
import { healthReport } from "./shared/health.ts";
import { isBelowMinimum, forceUpdatePayload } from "./shared/config.ts";
import { reportEmailConfig } from "./shared/email.ts";
import { initSentry } from "./shared/sentry.ts";
import { subscriptionVerificationMode } from "./shared/subscription-verification.ts";

// Initialize error reporting before we start serving so every logError() and
// the top-level handler catch routes to the Daily OK Sentry project.
initSentry();
reportEmailConfig();

// Import function handlers
import { handleSendCheckinNotification } from "./functions/send-checkin-notification/index.ts";
import { handleProcessCheckinResponse } from "./functions/process-checkin-response/index.ts";
import { handleUndoCheckin } from "./functions/undo-checkin/index.ts";
import { handleEscalationTick } from "./functions/escalation-tick/index.ts";
import { handleOnDemandCheckin } from "./functions/on-demand-checkin/index.ts";
import { handleCancelEscalation } from "./functions/cancel-escalation/index.ts";
import { handleRegisterLiveActivityToken } from "./functions/register-live-activity-token/index.ts";
import { handleAppStoreNotifications } from "./functions/app-store-notifications/index.ts";
import { handleSubscriptionWebhook } from "./functions/subscription-webhook/index.ts";
import { handleInviteReceiver } from "./functions/invite-receiver/index.ts";
import { handleInviteNudge } from "./functions/invite-nudge/index.ts";
import { handleMemberLeft } from "./functions/member-left/index.ts";
import { handleFamilyViewers } from "./functions/family-viewers/index.ts";
import { handleSubscriptionCancellation } from "./functions/subscription-cancellation/index.ts";
import { handleConfirmDelivery } from "./functions/confirm-delivery/index.ts";
import { handleReportLocation } from "./functions/report-location/index.ts";
import { handleHeartbeat } from "./functions/heartbeat/index.ts";
import { handleAutoJoin } from "./functions/auto-join/index.ts";
import { handleRedeemCode } from "./functions/redeem-code/index.ts";
import { handlePreviewInvite } from "./functions/preview-invite/index.ts";
import { handleLinkAppleId } from "./functions/link-apple-id/index.ts";
import { handleAdminMetrics } from "./functions/admin-metrics/index.ts";
import { handleAdminUsers } from "./functions/admin-users/index.ts";
import { handleAdminBlog } from "./functions/admin-blog/index.ts";
import { handleAdminBlogAi } from "./functions/admin-blog-ai/index.ts";
import { handleAdminSocial } from "./functions/admin-social/index.ts";
import { handleGenerateNextArticle } from "./functions/generate-next-article/index.ts";
import { handleIngestMetrics } from "./functions/ingest-metrics/index.ts";
import { handleSendDigest } from "./functions/send-digest/index.ts";
import { EMAIL_LINK_PATHS, handleEmailLink } from "./functions/email-links/index.ts";
import { dispatchHealth } from "./functions/dispatch-health/index.ts";
import { textCheckinsEnabled } from "./shared/text-checkins.ts";
import { handleTwilioInbound } from "./functions/twilio-inbound/index.ts";
import { handleTextReceiver } from "./functions/text-receiver/index.ts";

const BUILD_COMMIT = buildCommit((name) => Deno.env.get(name));

type FunctionHandler = (req: Request, auth: AuthResult) => Promise<Response>;

// Routes that require service role (internal/pg_cron only)
const serviceRoleOnlyRoutes = PG_CRON_ROUTES;

// Routes authenticated by a shared webhook secret instead of a Supabase JWT.
// Map: route path -> env var name holding the secret. Bypasses verifyRequest;
// the secret is checked before rate limiting and routing.
const webhookSecretRoutes: Record<string, string> = {
  "/generate-next-article": "BLOG_GENERATION_WEBHOOK_SECRET",
  "/ingest-metrics": "INGEST_METRICS_WEBHOOK_SECRET",
};

// Text check-ins (TOP-015). While they are off neither route exists.
const TEXT_CHECKINS = textCheckinsEnabled();

// Routes whose handler authenticates the request itself. Twilio signs its requests; a
// call for help among them must never be rate limited. Apple signs the body of its
// notifications and can send neither a JWT nor a shared secret. Not rate
// limited: a forged request is refused before any database work, while refusing a
// real one would delay a renewal until Apple's next attempt, an hour or more later.
const selfAuthenticatedRoutes: ReadonlySet<string> = new Set([
  "/app-store-notifications",
  ...(TEXT_CHECKINS ? ["/twilio-inbound"] : []),
]);

// All routes
const routes: Record<string, FunctionHandler> = {
  "/send-checkin-notification": handleSendCheckinNotification,
  "/process-checkin-response": handleProcessCheckinResponse,
  "/undo-checkin": handleUndoCheckin,
  "/escalation-tick": handleEscalationTick,
  "/on-demand-checkin": handleOnDemandCheckin,
  "/cancel-escalation": handleCancelEscalation,
  "/register-live-activity-token": handleRegisterLiveActivityToken,
  "/app-store-notifications": handleAppStoreNotifications,
  "/subscription-webhook": handleSubscriptionWebhook,
  "/invite-receiver": handleInviteReceiver,
  "/invite-nudge": handleInviteNudge,
  "/member-left": handleMemberLeft,
  "/family-viewers": handleFamilyViewers,
  "/subscription-cancellation": handleSubscriptionCancellation,
  "/confirm-delivery": handleConfirmDelivery,
  "/report-location": handleReportLocation,
  "/heartbeat": handleHeartbeat,
  "/auto-join": handleAutoJoin,
  "/redeem-code": handleRedeemCode,
  "/preview-invite": handlePreviewInvite,
  "/link-apple-id": handleLinkAppleId,
  "/admin-metrics": handleAdminMetrics,
  "/admin-users": handleAdminUsers,
  "/admin-blog": handleAdminBlog,
  "/admin-blog-ai": handleAdminBlogAi,
  "/admin-social": handleAdminSocial,
  "/generate-next-article": handleGenerateNextArticle,
  "/ingest-metrics": handleIngestMetrics,
  "/send-digest": handleSendDigest,
  ...(TEXT_CHECKINS ? { "/twilio-inbound": handleTwilioInbound, "/text-receiver": handleTextReceiver } : {}),
};

const ALLOWED_ORIGIN = Deno.env.get("ALLOWED_ORIGIN") || "https://dailyok.net";

function corsHeaders(req?: Request): Record<string, string> {
  const origin = req?.headers.get("Origin") || "";
  // Allow requests with no Origin header (iOS app, server-to-server, pg_cron)
  // Only set CORS headers when the request origin matches the allowed origin
  if (!origin || origin === ALLOWED_ORIGIN) {
    return {
      "Access-Control-Allow-Origin": ALLOWED_ORIGIN,
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type, Authorization, X-App-Version, X-App-Platform",
    };
  }
  // Disallowed origin — return empty CORS headers (browser will block the response)
  return {};
}

const MAX_BODY_SIZE = 102400; // 100 KB
// Route-specific overrides for endpoints that legitimately receive large
// payloads (e.g., daily metrics ingest from Make.com — 28 days × N posts).
const LARGE_BODY_LIMITS: Record<string, number> = {
  "/ingest-metrics": 5_242_880, // 5 MB
};

/**
 * JSON response with CORS headers applied. Use this for every non-OPTIONS
 * response so browsers can always read the body (including error responses).
 */
function jsonWithCors(body: unknown, status: number, req: Request, extraHeaders: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      ...corsHeaders(req),
      ...extraHeaders,
    },
  });
}

/**
 * Re-wrap a handler response so CORS is guaranteed on the outbound response.
 * Reads the body as text (rather than transferring the ReadableStream) because
 * re-constructing a Response from `response.body` has been observed to drop
 * added headers on non-2xx responses under some runtimes.
 */
async function withCors(response: Response, req: Request): Promise<Response> {
  const body = response.body ? await response.text() : null;
  const headers = new Headers(response.headers);
  for (const [key, value] of Object.entries(corsHeaders(req))) {
    headers.set(key, value);
  }
  const origin = req.headers.get("Origin") || "";
  if (origin && origin !== ALLOWED_ORIGIN) {
    // Help operators diagnose ALLOWED_ORIGIN misconfiguration.
    logError(`CORS origin mismatch on ${new URL(req.url).pathname}`, null, {
      // deno-lint-ignore no-explicit-any
      ...( { originReceived: origin, originAllowed: ALLOWED_ORIGIN } as any),
    });
  }
  return new Response(body, {
    status: response.status,
    headers,
  });
}

async function handler(req: Request): Promise<Response> {
  const url = new URL(req.url);
  const path = url.pathname;

  // Health check (no auth required)
  if (path === "/health") {
    return jsonWithCors(healthReport(BUILD_COMMIT), 200, req);
  }

  // Are prompts still going out? Separate from /health, which decides whether
  // this container is up and must not fail because pg_cron stopped.
  if (path === "/health/dispatch" && (req.method === "GET" || req.method === "HEAD")) {
    const { httpStatus, body } = await dispatchHealth();
    return jsonWithCors(body, httpStatus, req, { "Cache-Control": "no-store" });
  }

  // Enforce request body size limit for POST requests
  if (req.method === "POST") {
    const contentLength = req.headers.get("Content-Length");
    const limit = LARGE_BODY_LIMITS[path] ?? MAX_BODY_SIZE;
    if (contentLength && parseInt(contentLength, 10) > limit) {
      return jsonWithCors({ error: "Request body too large" }, 413, req);
    }
  }

  // Pages opened from an email. The signed token in the link is the only
  // credential, and no other site has a reason to call them, so no CORS.
  if (EMAIL_LINK_PATHS.has(path)) {
    return await withRequestLogging(path, undefined, () => handleEmailLink(req));
  }

  // CORS preflight
  if (req.method === "OPTIONS") {
    const origin = req.headers.get("Origin") || "";
    if (origin && origin !== ALLOWED_ORIGIN) {
      return jsonWithCors({ error: "Forbidden: origin not allowed" }, 403, req);
    }
    return new Response(null, { headers: corsHeaders(req) });
  }

  // Webhook-secret routes: bypass JWT verification and authenticate via
  // X-Webhook-Secret header. Used by Make.com scenarios that don't hold a
  // Supabase JWT. Each route declares which env var holds its expected secret.
  let auth: AuthResult;
  const secretEnvVar = webhookSecretRoutes[path];
  if (secretEnvVar) {
    const expected = Deno.env.get(secretEnvVar);
    if (!expected || expected.trim() === "") {
      logError(`${path} misconfigured: ${secretEnvVar} not set`, new Error("missing secret env"), { path });
      return jsonWithCors({ error: "Service misconfigured" }, 500, req);
    }
    const provided = req.headers.get("X-Webhook-Secret") || "";
    if (provided !== expected) {
      return jsonWithCors({ error: "Unauthorized" }, 401, req);
    }
    auth = { authenticated: true, isServiceRole: true };
  } else if (selfAuthenticatedRoutes.has(path)) {
    auth = { authenticated: false, isServiceRole: false };
  } else {
    // Verify authentication (JWT or service role key)
    auth = await verifyRequest(req);
    if (!auth.authenticated) {
      return jsonWithCors({ error: "Unauthorized" }, 401, req);
    }
  }

  // Rate limiting
  if (auth.isServiceRole) {
    const rateLimitResult = checkServiceRoleRateLimit(path);
    if (!rateLimitResult.allowed) {
      return jsonWithCors({ error: "Too many requests" }, 429, req, {
        "Retry-After": String(rateLimitResult.retryAfterSeconds),
      });
    }
  } else if (auth.userId) {
    const rateLimitResult = checkRateLimit(auth.userId, path);
    if (!rateLimitResult.allowed) {
      return jsonWithCors({ error: "Too many requests" }, 429, req, {
        "Retry-After": String(rateLimitResult.retryAfterSeconds),
      });
    }
  }

  // Force-update gate: a client build below the platform floor (CLAUDE.md
  // MIN_SUPPORTED_*_APP_VERSION) is told to update with a 426 instead of being
  // served. Only applies to authenticated client (JWT) traffic — never service
  // role or webhook calls. Fails open when the version header is absent (older
  // builds) or the floor is disabled, so nothing breaks until a floor is set.
  if (!auth.isServiceRole && !secretEnvVar) {
    const clientVersion = req.headers.get("X-App-Version");
    const clientPlatform = req.headers.get("X-App-Platform");
    if (isBelowMinimum(clientPlatform, clientVersion)) {
      logInfo("Rejecting below-floor client build", {
        path,
        userId: auth.userId,
      });
      return jsonWithCors(forceUpdatePayload(clientPlatform), 426, req);
    }
  }

  // Service-role-only routes (internal calls from pg_cron)
  if (serviceRoleOnlyRoutes.has(path) && !auth.isServiceRole) {
    return jsonWithCors({ error: "Forbidden: service role required" }, 403, req);
  }

  // Route to function handler
  const functionHandler = routes[path];
  if (functionHandler) {
    return withRequestLogging(path, auth.userId, async () => {
      try {
        const response = await functionHandler(req, auth);
        return await withCors(response, req);
      } catch (error) {
        logError(`Unhandled error in ${path}`, error, { path, userId: auth.userId });
        // `details` stays for response-shape compatibility, but no longer echoes
        // the raw exception (SQL fragments, table and column names) to callers.
        // The full error is in the log line above.
        return jsonWithCors(
          { error: "Internal server error", details: "An unexpected error occurred." },
          500,
          req,
        );
      }
    });
  }

  return jsonWithCors({ error: "Not found" }, 404, req);
}

console.log(`Daily OK Edge Functions server running on port ${PORT}`);
Deno.serve({ port: PORT }, handler);
