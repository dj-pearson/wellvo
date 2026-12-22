import { assertEquals } from "std/assert/mod.ts";
import { classifyText } from "./sms-keywords.ts";
import type { TextKind } from "./sms-keywords.ts";

const cases: Record<TextKind, string[]> = {
  yes: ["YES", "yes", "Yes.", " yes! ", "Y", "Yes please", "yes I'm fine", "Yep"],
  ok: ["OK", "ok", "Ok.", "FINE", "1", "K", "okay", "I'm ok", "I\u2019m fine thanks", "All good", "I am doing well", "\u{1F44D}", "\u{1F44D}\u{1F3FC}", "ok love mom", "O.K.", "Good morning, ok"],
  no: ["NO", "no thanks", "Wrong number"],
  help: [
    "HELP", "help", "Help!!", "HELPPP", "hlep", "please help me", "SOS", "911", "I fell", "I've fallen", "I am hurt",
    "not ok", "I'm not okay", "no I'm not fine", "not feeling well", "I can't get up", "chest pain", "ok but I fell",
    "yes I need help", "can't stop bleeding", "help?", "stop it hurts",
    "I need a doctor", "call the police",
  ],
  call_me: ["call me", "OK, please call me", "CALL"],
  stop: ["STOP", "stop", "Stop.", "STOPALL", "unsubscribe", "Cancel", "END", "quit", "opt-out", "Please stop texting me", "stop sending these"],
  start: ["START", "unstop"],
  unclear: [
    "", "  ", "ok?", "Who is this?", "Good morning", "I'll be there at 5", "stop by later", "Is it ok to eat bread",
    'Liked "Daily OK: Reply OK if you\'re fine, or HELP if you need help."',
    "Loved \u201cDaily OK: Reply OK if you're fine, or HELP if you need help.\u201d",
    "Laughed at \u201cHELP\u201d",
    // Google Messages, to our own prompt.
    "\u{1F44D} to \u201cDaily OK: Reply OK if you're fine, or HELP if you need help. STOP to end.\u201d",
    " \u2764\ufe0f to \"HELP\" ",
  ],
};

for (const [kind, texts] of Object.entries(cases)) {
  Deno.test(`texts that mean ${kind}`, () => {
    for (const text of texts) assertEquals([text, classifyText(text)], [text, kind]);
  });
}

Deno.test("what Twilio recognised itself counts, because it acts on it", () => {
  assertEquals(classifyText("arret", "STOP"), "stop");
  assertEquals(classifyText("inicio", "START"), "start");
  assertEquals(classifyText("ayuda", "HELP"), "help");
  assertEquals(classifyText("ok", null), "ok");
});
