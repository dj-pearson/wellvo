import { assert, assertEquals, assertMatch } from "std/assert/mod.ts";
import { buildFriendAlert, friendUrgentMessage, nobodyAlertedText, soloPromptBody } from "./solo-copy.ts";

Deno.test("a friend is spoken to as a friend, on every channel, with a way to call", () => {
  const alert = buildFriendAlert("Sam", "receiver", "request");
  const texts = [
    alert.apns.aps.alert.title, alert.apns.aps.alert.body, alert.fcm.title, alert.fcm.body, alert.sms,
    friendUrgentMessage("Sam checked in but indicated they need help."),
  ];
  for (const text of texts) {
    assert(!/family|caregiver|loved one|owner/i.test(text), text);
    assert(text.includes("Sam"), text);
  }
  for (const text of [alert.apns.aps.alert.body, alert.fcm.body, alert.sms, texts[5]]) assertMatch(text, /friends/);
  assertEquals(alert.apns.aps.category, "URGENT_ALERT");
  assertEquals([alert.apns.receiver_id, alert.fcm.data?.receiver_id], ["receiver", "receiver"]);
  assertEquals([alert.fcm.data?.type, alert.fcm.data?.recipient_role], ["urgent_alert", "viewer"]);
  assertMatch(alert.sms, /Reply STOP to opt out\.$/);
});

Deno.test("the prompt promises an alert only when there is someone to send it to", () => {
  assertMatch(soloPromptBody(2, true), /we'll alert your friends/);
  assertMatch(soloPromptBody(0, true), /Nobody will be alerted/);
  assertMatch(soloPromptBody(2, false), /Nobody will be alerted/);
  assertEquals(soloPromptBody(null, true), "Tap to check in.");
});

Deno.test("having no friends and not reaching them are told apart", () => {
  assertMatch(nobodyAlertedText(0).body, /there is nobody to alert/);
  assertMatch(nobodyAlertedText(2).body, /couldn't reach any of your friends/);
});
