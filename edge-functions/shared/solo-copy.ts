/**
 * What people are told in a solo family (TOP-016): one person checks in for
 * themselves, and the others are friends, not caregivers. Pure.
 */

import type { AlertMessage } from "./alert-delivery.ts";

const ASKED_US = "You're one of the friends they asked us to tell.";

/**
 * The missed check-in, for a friend. There is no owner who heard first, so it is
 * as loud as the owner's alert in a family, and has the same "Call Now" button.
 */
export function buildFriendAlert(name: string, receiverId: string, requestId: string | undefined): AlertMessage {
  const title = `${name} missed a check-in`;
  const body = `${name} hasn't answered our reminders. ${ASKED_US} Please call or text them.`;
  return {
    apns: {
      aps: {
        alert: { title, body },
        sound: "urgent.caf",
        "interruption-level": "time-sensitive",
        "thread-id": `alert-${requestId}`,
        category: "URGENT_ALERT",
      },
      checkin_request_id: requestId,
      // "Call Now" looks the number up by receiver_id.
      receiver_id: receiverId,
      type: "viewer_alert",
    },
    apnsOptions: { priority: 10 },
    fcm: {
      title,
      body,
      data: {
        checkin_request_id: requestId ?? "",
        // The Android app shows "viewer_alert" as a location alert, without a
        // way to call.
        type: "urgent_alert",
        receiver_id: receiverId,
        recipient_role: "viewer",
      },
    },
    sms: `Daily OK: ${name} missed a check-in and hasn't answered our reminders. ${ASKED_US} ` +
      `Please call or text them. Reply STOP to opt out.`,
    email: { kind: "missed_checkin", title, text: body, receiverName: name, checkinRequestId: requestId },
  };
}

/** Need Help and Call Me, for a friend. `message` is buildUrgentAlertText's. */
export function friendUrgentMessage(message: string): string {
  return `${message} ${ASKED_US}`;
}

/** The daily prompt. `friends` is null when they could not be counted. */
export function soloPromptBody(friends: number | null, alertsOn: boolean): string {
  if (!alertsOn) return "Tap to check in. Nobody will be alerted if you miss it, because you turned alerts off.";
  if (friends === null) return "Tap to check in.";
  return friends > 0
    ? "Tap to check in. If you miss it, we'll alert your friends."
    : "Tap to check in. Nobody will be alerted if you miss it, because you haven't added any friends yet.";
}

/** Told to the person who missed the check-in when no alert got through. */
export function nobodyAlertedText(friends: number): { title: string; body: string } {
  return {
    title: "Nobody was alerted",
    body: friends > 0
      ? "You missed a check-in, and we couldn't reach any of your friends. Ask them to turn on notifications in Daily OK."
      : "You missed a check-in, and there is nobody to alert. Add a friend so someone is told next time.",
  };
}
