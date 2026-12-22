import { assert, assertEquals, assertMatch } from "std/assert/mod.ts";
import * as copy from "./sms-copy.ts";

const all: Record<string, string> = {
  consent: copy.buildConsentText("Anna", "09:05"),
  scheduled: copy.buildPromptText("Anna", "scheduled"),
  onDemand: copy.buildPromptText("Anna", "on_demand"),
  reminder: copy.buildReminderText("Anna"),
  checkedIn: copy.checkedInReply(copy.listNames(["Anna", "Ben"])),
  welcome: copy.welcomeReply("Anna", "13:30"),
  resumed: copy.resumedReply("Anna"),
  resumedButOff: copy.resumedButOffReply("Anna"),
  noRoom: copy.noRoomReply("Anna"),
  declined: copy.declinedReply(),
  helpReached: copy.helpReached("Anna"),
  callReached: copy.callReached("Anna"),
  helpNotReached: copy.helpNotReached("Anna"),
  helpBeforeConsent: copy.helpBeforeConsent("Anna"),
  unclear: copy.unclearReply(),
  unclearConsent: copy.unclearConsentReply("Anna"),
};

Deno.test("every text names the sender and stays in the cheap alphabet", () => {
  for (const [name, text] of Object.entries(all)) {
    assertMatch(text, /^Daily OK: [\x20-\x7e]+$/, name);
    assert(text.length <= 306, `${name} is ${text.length} characters, over two parts`);
  }
  for (const name of ["scheduled", "onDemand", "reminder"]) assert(all[name].length <= 160, `${name}: ${all[name].length}`);
});

Deno.test("the consent text says who, how often, what it costs and how to answer", () => {
  for (const part of ["Anna", "9:05 AM", "msgs/day", "rates may apply", "YES", "NO", "HELP", "STOP", "dailyok.net/terms"]) {
    assert(all.consent.includes(part), part);
  }
});

Deno.test("a name that could carry a message to a stranger is left out", () => {
  for (const name of ["Win big at evil.com", "http://x", "Call 5005550010", "a/b", "x".repeat(41), "", "User", "<b></b>"]) {
    assertEquals(copy.nameForText(name, "Your family"), "Your family", name);
  }
  for (const name of ["Anna", "Dr. Kim", "Mary-Jane O'Neil", "Zo\u00eb"]) assertEquals(copy.nameForText(name, "x"), name);
});

Deno.test("names in a list", () => {
  assertEquals(copy.listNames(["Anna"]), "Anna");
  assertEquals(copy.listNames(["Anna", "Ben", "Cara"]), "Anna, Ben and Cara");
  assertEquals(copy.listNames(["Anna", "Anna"]), "Anna");
  assertEquals(copy.listNames([]), "your family");
});
