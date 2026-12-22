/**
 * The pages behind the links in an email (TOP-012): "I've got this" and
 * unsubscribe.
 *
 * Opening a link changes nothing. Mail scanners and previews open every link in
 * an email, so the change needs the button on the page, which POSTs. Mail apps
 * send the same POST for their own unsubscribe button (RFC 8058).
 */

import { supabaseAdmin } from "../../shared/supabase.ts";
import { verifyLink } from "../../shared/email-links.ts";
import type { EmailCategory, EmailLink } from "../../shared/email-links.ts";
import { html } from "../../shared/html.ts";
import { logError } from "../../shared/logger.ts";
import { sanitizeDisplayName } from "../../shared/validation.ts";

const ACKNOWLEDGE = "/email/acknowledge";
const UNSUBSCRIBE = "/email/unsubscribe";
export const EMAIL_LINK_PATHS: ReadonlySet<string> = new Set([ACKNOWLEDGE, UNSUBSCRIBE]);

interface Page {
  status: number;
  heading: string;
  text: string;
  /** Submits the same link again, as a POST. */
  button?: string;
}

const FAILED: Page = {
  status: 503,
  heading: "That didn't work",
  text: "Something went wrong on our side and nothing was changed. Please try again in a minute.",
};

export async function handleEmailLink(req: Request): Promise<Response> {
  const { pathname, searchParams } = new URL(req.url);
  await req.body?.cancel();
  const confirmed = req.method === "POST";
  if (!confirmed && req.method !== "GET" && req.method !== "HEAD") {
    return new Response(null, { status: 405, headers: { Allow: "GET, HEAD, POST" } });
  }
  const token = searchParams.get("token") ?? "";
  const secret = Deno.env.get("EMAIL_LINK_SECRET")?.trim();
  const action = pathname === ACKNOWLEDGE ? "acknowledge" : "unsubscribe";
  const verified = secret ? await verifyLink(secret, token, action, Date.now()) : { status: "invalid" as const };
  if (verified.status === "expired") {
    return render({
      status: 410,
      heading: "This link has expired",
      text: "Open the Daily OK app to see what is happening now.",
    }, token);
  }
  if (verified.status === "invalid") {
    return render({
      status: 400,
      heading: "This link doesn't work",
      text: "It may have been cut off. Try opening it from the email again.",
    }, token);
  }
  try {
    const page = await (verified.link.action === "acknowledge"
      ? acknowledge(verified.link.id, confirmed)
      : unsubscribe(verified.link, confirmed));
    return render(page, token);
  } catch (error) {
    logError("Email link failed", error, { path: pathname });
    return render(FAILED, token);
  }
}

interface AcknowledgeResult {
  outcome: "ready" | "acknowledged" | "handled" | "resolved" | "used" | "gone";
  receiver_name?: string | null;
  handled_by?: string | null;
}

async function acknowledge(eventId: string, confirmed: boolean): Promise<Page> {
  const { data, error } = await supabaseAdmin.rpc("acknowledge_from_email", {
    p_event_id: eventId,
    p_confirm: confirmed,
  });
  if (error) throw new Error(error.message);
  const result = data as AcknowledgeResult;
  const name = sanitizeDisplayName(result.receiver_name || "") || "your family member";
  switch (result.outcome) {
    case "ready":
      return {
        status: 200,
        heading: `Are you checking on ${name}?`,
        text: "Your family will see in the app that you are looking after it. " +
          `Daily OK can still alert others until ${name} checks in.`,
        button: "I've got this",
      };
    case "acknowledged":
      return {
        status: 200,
        heading: "You've got this",
        text: `The app now shows that you are looking after it. Please call ${name} or check on them in person.`,
      };
    case "handled":
      return {
        status: 200,
        heading: `${sanitizeDisplayName(result.handled_by || "") || "Someone else"} is on it`,
        text: `They said they are checking on ${name}. You don't need to do anything here.`,
      };
    case "resolved":
      return { status: 200, heading: `${name} has checked in`, text: "There is nothing left to do." };
    case "used":
      return {
        status: 409,
        heading: "This link was already used",
        text: "Open the Daily OK app to see who is looking after it.",
      };
    case "gone":
      return {
        status: 410,
        heading: "This alert is no longer open",
        text: "Open the Daily OK app to see what is happening now.",
      };
  }
}

const UNSUBSCRIBE_COPY: Record<EmailCategory, { ask: string; stays: string; done: string }> = {
  safety_alerts: {
    ask: "Stop alert emails?",
    stays: "You will no longer get an email when someone misses a check-in or asks for help. " +
      "Notifications and texts are not affected.",
    done: "Alert emails are off",
  },
  lifecycle: {
    ask: "Stop setup and account emails?",
    stays: "Alerts about missed check-ins and requests for help are not affected.",
    done: "Setup and account emails are off",
  },
};

async function unsubscribe(
  link: Extract<EmailLink, { action: "unsubscribe" }>,
  confirmed: boolean,
): Promise<Page> {
  const copy = UNSUBSCRIBE_COPY[link.category];
  if (!confirmed) return { status: 200, heading: copy.ask, text: copy.stays, button: "Stop these emails" };
  // Names one category only: the upsert leaves the other as it is.
  const { error } = await supabaseAdmin
    .from("email_preferences")
    .upsert(
      { user_id: link.id, [link.category]: false, updated_at: new Date().toISOString() },
      { onConflict: "user_id" },
    );
  // The account is gone, and its emails with it.
  if (error && error.code !== "23503") throw new Error(error.message);
  return { status: 200, heading: copy.done, text: copy.stays };
}

function render(page: Page, token: string): Response {
  const body = html`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${page.heading} - Daily OK</title>
<style>
body { margin: 0; padding: 48px 24px; background: #fff; color: #1c2b22; font: 18px/1.5 Helvetica, Arial, sans-serif; }
main { max-width: 34rem; margin: 0 auto; }
h1 { font-size: 1.75rem; line-height: 1.2; margin: 0 0 16px; overflow-wrap: anywhere; }
p { margin: 0 0 24px; }
button { font: inherit; font-weight: bold; padding: 14px 24px; border: 0; border-radius: 8px; background: #1b7f46; color: #fff; cursor: pointer; }
button:focus-visible { outline: 3px solid #1c2b22; outline-offset: 3px; }
</style>
</head>
<body><main>
<h1>${page.heading}</h1>
<p>${page.text}</p>
${page.button && html`<form method="post" action="?token=${encodeURIComponent(token)}"><button type="submit">${page.button}</button></form>`}
</main></body>
</html>`;
  return new Response(body.value, {
    status: page.status,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      // The address holds the token.
      "Referrer-Policy": "no-referrer",
      "X-Robots-Tag": "noindex",
      "X-Content-Type-Options": "nosniff",
      "Content-Security-Policy":
        "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
    },
  });
}
