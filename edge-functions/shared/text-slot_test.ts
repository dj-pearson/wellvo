import { assertEquals } from "std/assert/mod.ts";
import { answeredSlot } from "./text-slot.ts";

// 2026-03-02 is a Monday. New York is UTC-5 until March 8.
const at = (time: string) => new Date(`2026-03-02T${time}:00-05:00`);
const twice = {
  timezone: "America/New_York",
  schedule_type: "custom",
  custom_schedule: { multiTimes: { mon: ["08:00", "20:00"], tue: ["09:00"] } },
};
const open = (slot_key: string | null, time: string) => ({ id: time, slot_key, created_at: at(time).toISOString() });

Deno.test("an open prompt decides, the newest first", () => {
  assertEquals(answeredSlot([open("08:00", "08:00")], twice, at("11:30")), "08:00");
  assertEquals(answeredSlot([open("08:00", "08:00"), open("20:00", "20:00")], twice, at("20:05")), "20:00");
  assertEquals(answeredSlot([open("08:00", "08:00"), open(null, "09:00")], twice, at("09:01")), null, "asked on demand");
});

Deno.test("with nothing open, only a window close by", () => {
  assertEquals(answeredSlot([], twice, at("07:15")), "08:00");
  assertEquals(answeredSlot([], twice, at("19:00")), "20:00");
  assertEquals(answeredSlot([], twice, at("15:00")), null, "3pm does not answer for 8pm");
});

Deno.test("one window a day has no key, as in the apps", () => {
  assertEquals(answeredSlot([], { ...twice, schedule_type: "daily" }, at("08:00")), null);
  assertEquals(answeredSlot([], twice, new Date(at("09:00").getTime() + 86_400_000)), null);
  assertEquals(answeredSlot([], { ...twice, timezone: "Not/AZone" }, at("08:00")), null);
  assertEquals(answeredSlot([], { timezone: null, schedule_type: null, custom_schedule: null }, at("08:00")), null);
});
