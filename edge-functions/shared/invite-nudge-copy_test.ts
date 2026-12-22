import { assert, assertEquals, assertStringIncludes } from "std/assert/mod.ts";
import { ownerEmail, ownerPush, receiverText } from "./invite-nudge-copy.ts";

const invite = { receiver_name: "Dad", owner_name: "Sam", token: "ab12", pairing_code: "123456" };
const LINK = "https://dailyok.net/invite/ab12?code=123456";

// TOP-013.
Deno.test("only the 72 hour push offers the setup code", () => {
  const [first, last] = [ownerPush(invite, 24), ownerPush(invite, 72)];
  assertEquals(first.title, "Dad hasn't set up Daily OK yet");
  assert(!first.body.includes("123456"));
  assertStringIncludes(last.body, "setup code: 123456");
  // A push crosses Apple's and Google's servers and shows on a locked phone.
  for (const { title, body } of [first, last]) assert(!(title + body).includes("ab12"));
});

// Android lists no open invites and cannot cancel one: its Family tab only invites anew.
Deno.test("owners are sent only to what every installed app has", () => {
  assertStringIncludes(ownerPush(invite, 24).body, "invite them again from the Family tab");
  for (const stage of [24, 72] as const) {
    const words = ownerEmail(invite, stage).paragraphs.join("\n");
    assertStringIncludes(words, "you can ignore this");
    assert(!words.includes("cancel") || words.includes("On an iPhone you can also cancel"), words);
  }
});

Deno.test("both owner emails carry the working link, and the last one leads with the code", () => {
  for (const stage of [24, 72] as const) {
    assertStringIncludes(ownerEmail(invite, stage).paragraphs.join("\n"), LINK);
  }
  const lead = (stage: 24 | 72) => ownerEmail(invite, stage).paragraphs[1];
  assert(!lead(24).includes("123456"));
  assertStringIncludes(lead(72), "123456");
});

Deno.test("an invite without a name or a code still reads right", () => {
  const bare = { ...invite, receiver_name: null, pairing_code: null };
  assertEquals(ownerPush(bare, 72), ownerPush(bare, 24));
  assertStringIncludes(ownerPush(bare, 72).title, "Your family member hasn't");
  for (const words of [ownerEmail(bare, 72).paragraphs.join("\n"), receiverText(bare)]) {
    assertStringIncludes(words, "https://dailyok.net/invite/ab12");
    assert(!words.includes("null") && !words.includes("?code="), words);
  }
});

Deno.test("the text says who, how to stop, and that it is the only one", () => {
  const text = receiverText(invite);
  for (const part of ["Sam invited you", LINK, "Reply STOP", "won't text you about this again"]) {
    assertStringIncludes(text, part);
  }
});

Deno.test("only a plain name goes out from our number", () => {
  for (const name of ["Sam", "Mary-Jane O'Neil", "St. John", "Sam Jr.", "Jos\u00e9", "\u674e\u5c0f\u9f99"]) {
    assertStringIncludes(receiverText({ ...invite, owner_name: name }), `Daily OK: ${name} invited`);
  }
  for (const name of [null, "", "User", "evil.example", "Sam https://evil.example", "Win $500 now!", "555 0100", "a".repeat(41)]) {
    assertStringIncludes(receiverText({ ...invite, owner_name: name }), "Daily OK: Someone in your family invited");
  }
});
