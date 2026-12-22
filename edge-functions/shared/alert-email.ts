/** The email leg of a missed check-in or urgent alert (TOP-012). */

import { sendTrackedEmail } from "./email-delivery.ts";
import { ACKNOWLEDGE_LINK_MS, linkUrl } from "./email-links.ts";
import type { AlertRecipient, SendResult } from "./alert-fanout.ts";

export interface AlertEmail {
  kind: "missed_checkin" | "urgent";
  /** Same words as the push. */
  title: string;
  text: string;
  receiverName: string;
  /** What "I've got this" acknowledges. Without either, the button is left out. */
  alertId?: string | null;
  checkinRequestId?: string | null;
}

/** Null when this person gets no alert emails. */
export function sendAlertEmail(recipient: AlertRecipient, alert: AlertEmail): Promise<SendResult | null> {
  // Without an id nothing ties a retry to this send, so it counts as a new one:
  // a repeated alert beats a missing one.
  const subject = alert.alertId ?? alert.checkinRequestId ?? crypto.randomUUID();
  return sendTrackedEmail({
    userId: recipient.userId,
    category: "safety_alerts",
    kind: alert.kind,
    dedupeKey: `${alert.kind}/${subject}/${recipient.role}/${recipient.userId}`,
    alertId: alert.alertId,
    checkinRequestId: alert.checkinRequestId,
    compose: async (event, config) => ({
      subject: alert.title.includes(alert.receiverName) ? alert.title : `${alert.title}: ${alert.receiverName}`,
      paragraphs: [
        alert.text,
        `Please call ${alert.receiverName} or check on them in person. ` +
        "If you think they are in danger, call your local emergency number.",
      ],
      button: event && (alert.alertId || alert.checkinRequestId)
        ? {
          label: "I've got this",
          url: await linkUrl(config, {
            action: "acknowledge",
            id: event.id,
            expiresAt: Date.parse(event.created_at) + ACKNOWLEDGE_LINK_MS,
          }),
          note: "Shows in the app that you are looking after it. The link works once, for 24 hours.",
        }
        : undefined,
    }),
  });
}
