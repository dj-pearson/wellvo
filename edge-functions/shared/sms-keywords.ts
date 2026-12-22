/**
 * What someone meant by a text (TOP-015). Pure.
 *
 * Where it is not clear, the order of the checks decides, and a call for help wins:
 * alerting a family for nothing costs a phone call.
 */

export type TextKind =
  | "stop"
  | "start"
  | "help"
  | "call_me"
  | "yes"
  | "ok"
  | "no"
  | "unclear";

const STOP = new Set([
  "STOP", "STOPALL", "STOP ALL", "UNSUBSCRIBE", "CANCEL", "END", "QUIT", "REVOKE", "OPTOUT", "OPT OUT",
]);
// In a sentence only when it is plainly about the texts: "please stop texting me",
// but not "can't stop bleeding".
const STOP_SENTENCE =
  /^(PLEASE )?(STOP|QUIT|DONT|DO NOT) (TEXTING|MESSAGING|SENDING|CONTACTING|TEXT|TEXTS|MESSAGE|MESSAGES|SEND|CONTACT|THESE|THIS)\b|^(PLEASE STOP|STOP PLEASE|STOP NOW|UNSUBSCRIBE ME|OPT ME OUT)$/;
const START = new Set(["START", "UNSTOP"]);

/** Typed in a hurry, or by unsteady hands. */
const HELP_WORD = /^(H+E+L+P+|HLEP|HEPL|HALP|SOS|MAYDAY|EMERGENCY|911|999|112)$/;
const DISTRESS_WORDS = new Set([
  "FELL", "FALLEN", "HURT", "HURTS", "HURTING", "INJURED", "BLEEDING", "BLED", "PAIN", "AMBULANCE",
  "UNWELL", "DIZZY", "FAINT", "FAINTED", "STROKE", "CHOKING", "BREATHE", "BREATHING", "STUCK", "SCARED",
  "SICK", "DYING", "TRAPPED", "UNCONSCIOUS",
]);
const DISTRESS_PHRASE =
  /\b(NOT|ISNT|ARENT|AINT|NEVER) (\w+ )?(OK|OKAY|FINE|WELL|GOOD|ALRIGHT|RIGHT|YES)\b|\bCANT (GET UP|MOVE|STAND|WALK|SEE|FEEL)\b|\b(HEART|CHEST) (ATTACK|PAINS?|HURTS)\b|\bHAD A FALL\b|\b(NEED|CALL|GET|SEND) (ME )?(AN? |THE |MY )?(DOCTOR|NURSE|POLICE|PARAMEDICS?)\b/;
const CALL_ME = /\b(CALL|RING|PHONE) ME\b|^(PLEASE )?CALL( PLEASE| NOW)?$/;

const YES_WORDS = new Set(["YES", "Y", "YEP", "YEAH", "YUP", "YE"]);
const OK_WORDS = new Set(["OK", "OKAY", "OKEY", "OKI", "K", "FINE", "1", "ALRIGHT"]);
const OK_PHRASE = /\b(IM|I AM|ALL|DOING|FEELING|EVERYTHINGS|EVERYTHING IS) (\w+ )?(GOOD|WELL|GREAT|RIGHT)\b/;
/** Words that change nothing about an "ok". Any other word makes it a sentence for a person to read. */
const FILLER = new Set([
  "I", "IM", "AM", "ITS", "IT", "IS", "ALL", "GOOD", "WELL", "GREAT", "RIGHT", "HERE", "TODAY", "NOW", "STILL",
  "VERY", "JUST", "DOING", "FEELING", "EVERYTHING", "EVERYTHINGS", "THANKS", "THANK", "YOU", "THX", "TY", "PLEASE",
  "MORNING", "AFTERNOON", "EVENING", "HI", "HELLO", "DEAR", "LOVE", "XX", "X", "XOX", "XO", "SWEETIE", "HONEY",
  "HON", "AND", "WE", "ARE", "SURE", "MAAM", "SIR", "TOO", "ME", "FROM", "MOM", "DAD", "MUM", "GRANDMA", "GRANDPA",
]);
const NO = new Set(["NO", "N", "NOPE", "NO THANKS", "NO THANK YOU", "NOT INTERESTED", "WRONG NUMBER"]);

/**
 * Reactions arrive as a text that quotes ours, which has HELP and OK in it. iPhones
 * send words (Liked "..."), Android phones the emoji itself.
 */
const REACTION = /^\s*(?:[^\p{L}\p{N}\s]\S{0,12} to\s+["\u201c\u00ab]|(liked|loved|disliked|laughed at|emphasized|questioned|removed an? \w+ from|reacted .{1,8} to)\s+(an? \w+|["\u201c\u00ab]))/iu;

/**
 * `optOutType` is what Twilio recognised itself, when Advanced Opt-Out is on. Its
 * STOP counts even if the words are not ours: from then on Twilio blocks the number.
 */
export function classifyText(body: string, optOutType?: string | null): TextKind {
  if (optOutType === "STOP") return "stop";
  if (optOutType === "START") return "start";
  if (REACTION.test(body)) return "unclear";
  const text = body
    .normalize("NFKC")
    .toUpperCase()
    .replace(/['\u2019\u2018`]/g, "")
    // The thumbs up on a phone keyboard, with or without a skin tone.
    .replace(/[\u{1F44D}\u{1F44C}\u2705]/gu, " OK ")
    .replace(/[^\p{L}\p{N}?]+/gu, " ")
    // "O.K."
    .replace(/\bO K\b/g, "OK")
    .trim();
  const asks = text.includes("?");
  const words = text.replaceAll("?", " ").split(" ").filter(Boolean);
  const plain = words.join(" ");

  if (STOP.has(plain) || STOP_SENTENCE.test(plain)) return "stop";
  if (START.has(plain)) return "start";
  if (words.some((w) => HELP_WORD.test(w) || DISTRESS_WORDS.has(w)) || DISTRESS_PHRASE.test(plain)) return "help";
  if (CALL_ME.test(plain)) return "call_me";
  if (optOutType === "HELP") return "help";
  if (asks || words.length === 0) return "unclear";
  if (NO.has(plain)) return "no";

  const affirms = (w: string) => YES_WORDS.has(w) || OK_WORDS.has(w);
  if (words.every((w) => affirms(w) || FILLER.has(w))) {
    // Consent takes a yes that stands first. "OK" is not one.
    if (YES_WORDS.has(words[0])) return "yes";
    if (words.some(affirms) || OK_PHRASE.test(plain)) return "ok";
  }
  return "unclear";
}
