import { assertEquals } from "jsr:@std/assert@1";
import {
  ANTHROPIC_DEFAULT_MODEL,
  ANTHROPIC_LIGHTWEIGHT_MODEL,
  THINKING_HEADROOM_TOKENS,
  type AiGenerateOptions,
  anthropicProfile,
  buildAnthropicRequest,
} from "./ai.ts";

const forcedTool: AiGenerateOptions = {
  system: "sys",
  messages: [{ role: "user", content: "write" }],
  maxTokens: 8000,
  temperature: 0.4,
  tools: [{ name: "publish_blog_post", description: "d", input_schema: { type: "object" } }],
  toolChoice: { type: "tool", name: "publish_blog_post" },
};
const sys = [{ type: "text", text: "sys" }];

Deno.test("fallback models are the current Sonnet and Haiku", () => {
  assertEquals(ANTHROPIC_DEFAULT_MODEL, "claude-sonnet-5-6");
  assertEquals(ANTHROPIC_LIGHTWEIGHT_MODEL, "claude-haiku-5-5");
});

Deno.test("Sonnet 5.5: no temperature, thinking off, forced tool becomes auto + instruction", () => {
  const { body, headers } = buildAnthropicRequest(forcedTool, "claude-sonnet-5-5", sys);
  assertEquals("temperature" in body, false);
  assertEquals(body.thinking, { type: "between_tools" });
  assertEquals(body.tool_choice, { type: "auto" });
  const system = body.system as Array<{ text: string }>;
  assertEquals(system.length, 2);
  assertEquals(system[0].text, "sys");
  assertEquals(system[1].text.includes("`publish_blog_post`"), true);
  assertEquals(body.fallbacks, "default");
  assertEquals(headers["anthropic-beta"], "server-side-fallback-2026-07-01");
});

Deno.test("Haiku 5.5: thinking disabled, forced tool_choice kept, no temperature", () => {
  const { body, headers } = buildAnthropicRequest(forcedTool, "claude-haiku-5-5", sys);
  assertEquals("temperature" in body, false);
  assertEquals(body.thinking, { type: "disabled" });
  assertEquals(body.tool_choice, { type: "tool", name: "publish_blog_post" });
  assertEquals((body.system as unknown[]).length, 1);
  assertEquals("fallbacks" in body, false);
  assertEquals(headers["anthropic-beta"], undefined);
});

Deno.test("Opus 5.5: thinking cannot be disabled, so effort low and no thinking field", () => {
  const { body } = buildAnthropicRequest(forcedTool, "claude-opus-5-5", sys);
  assertEquals("thinking" in body, false);
  assertEquals(body.output_config, { effort: "low" });
  assertEquals(body.tool_choice, { type: "auto" });
});

Deno.test("legacy Sonnet 4.6 keeps the old request shape (counter-check)", () => {
  const { body, headers } = buildAnthropicRequest(
    { ...forcedTool, prefill: "{" },
    "claude-sonnet-4-6",
    sys,
  );
  assertEquals(body.temperature, 0.4);
  assertEquals(body.tool_choice, { type: "tool", name: "publish_blog_post" });
  assertEquals("thinking" in body, false);
  const msgs = body.messages as Array<{ role: string; content: string }>;
  assertEquals(msgs[msgs.length - 1], { role: "assistant", content: "{" });
  assertEquals(headers, {});
});

Deno.test("prefill is dropped on current models", () => {
  const { body } = buildAnthropicRequest(
    { messages: [{ role: "user", content: "x" }], prefill: "{" },
    "claude-sonnet-5-5",
  );
  assertEquals((body.messages as unknown[]).length, 1);
  assertEquals("system" in body, false);
});

Deno.test("model classification", () => {
  for (const m of ["claude-sonnet-4-6", "claude-sonnet-4-5", "claude-haiku-4-5", "claude-opus-4-1", "claude-3-5-sonnet-latest", "claude-sonnet-4-20250514"]) {
    assertEquals(anthropicProfile(m).legacy, true, m);
  }
  for (const m of ["claude-sonnet-5-6", "claude-opus-5-6", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5", "claude-opus-4-7", "claude-opus-4-8", "claude-fable-5-2"]) {
    assertEquals(anthropicProfile(m).legacy, false, m);
  }
});

Deno.test("Sonnet 5.6 and Opus 5.6: no thinking field, effort low, auto tool_choice, headroom on max_tokens", () => {
  for (const m of ["claude-sonnet-5-6", "claude-opus-5-6"]) {
    const { body, headers } = buildAnthropicRequest({ ...forcedTool, maxTokens: 2500, prefill: "{" }, m, sys);
    assertEquals("thinking" in body, false, m);
    assertEquals("temperature" in body, false, m);
    assertEquals(body.output_config, { effort: "low" }, m);
    assertEquals(body.tool_choice, { type: "auto" }, m);
    assertEquals(body.max_tokens, 2500 + THINKING_HEADROOM_TOKENS, m);
    assertEquals((body.messages as unknown[]).length, 1, m);
    assertEquals(headers["anthropic-beta"], "server-side-fallback-2026-07-01", m);
  }
});

Deno.test("thinking-off models keep the caller's max_tokens (counter-check)", () => {
  for (const m of ["claude-haiku-5-5", "claude-sonnet-5-5", "claude-sonnet-4-6"]) {
    const { body } = buildAnthropicRequest({ ...forcedTool, maxTokens: 2500 }, m, sys);
    assertEquals(body.max_tokens, 2500, m);
  }
});

Deno.test("an unknown future model gets the conservative current shape", () => {
  const p = anthropicProfile("claude-sonnet-7");
  assertEquals(p, { legacy: false, forcedToolChoice: false, effort: "low", refusalFallback: false });
});
