/**
 * Unified AI client for Anthropic (preferred) and OpenAI (fallback).
 * Config comes from Coolify Team Shared Variables:
 *   AI_DEFAULT_PROVIDER      anthropic | openai
 *   ANTHROPIC_API_KEY | CLAUDE_API_KEY
 *   OPENAI_GLOBAL_API
 *   DEFAULT_AI_MODEL         main model id
 *   LIGHTWEIGHT_AI_MODEL     small-task model id
 *   AI_TEMPERATURE           default temperature (float)
 *   AI_MAX_RETRIES           integer, default 2
 *   AI_TIMEOUT_MS            integer, default 60000
 *   AI_ENABLE_CACHING        "true" to enable Anthropic prompt caching
 */

type Provider = "anthropic" | "openai";

export type AiModelSize = "default" | "lightweight";

export interface AiMessage {
  role: "user" | "assistant";
  content: string;
}

export interface AiTool {
  name: string;
  description: string;
  /** JSON schema for the tool's input. */
  input_schema: Record<string, unknown>;
}

export interface AiGenerateOptions {
  system?: string;
  messages: AiMessage[];
  maxTokens?: number;
  temperature?: number;
  modelSize?: AiModelSize;  // default => DEFAULT_AI_MODEL, lightweight => LIGHTWEIGHT_AI_MODEL
  /** Cache the system prompt (Anthropic only). Useful for pSEO batches. */
  cacheSystem?: boolean;
  /** JSON response mode — tells the model to return parseable JSON. */
  json?: boolean;
  /**
   * Assistant prefill string. Anthropic only — injected as an assistant
   * message so the model continues from there. The returned text will have
   * this prefix re-prepended so callers see the complete response.
   * Useful to force JSON-only output: set prefill to "{" and the model
   * cannot emit preamble, code fences, or prose before the object.
   */
  prefill?: string;
  /**
   * Per-call timeout override in ms. Defaults to AI_TIMEOUT_MS env var (60s).
   * Long generations (full blog articles) should set this explicitly to
   * avoid depending on env configuration.
   */
  timeoutMs?: number;
  /**
   * Per-call retry override. Defaults to AI_MAX_RETRIES env var (2). Set to
   * 0 for long-running generations to avoid stacking multiple long timeouts
   * on top of each other.
   */
  maxRetries?: number;
  /**
   * Tools the model can call. Anthropic only in this implementation.
   * When combined with toolChoice, forces the model to return structured
   * output (eliminates JSON-parse failures on long HTML payloads).
   */
  tools?: AiTool[];
  /**
   * Force a specific tool call. Anthropic only.
   *   { type: "tool", name: "publish_blog_post" } — must call that tool
   *   { type: "any" }                              — must call some tool
   *   { type: "auto" }                             — may call a tool (default)
   */
  toolChoice?: { type: "tool"; name: string } | { type: "any" } | { type: "auto" };
}

export interface AiGenerateResult {
  text: string;
  provider: Provider;
  model: string;
  inputTokens?: number;
  outputTokens?: number;
  cacheCreationTokens?: number;
  cacheReadTokens?: number;
}

export class AiError extends Error {
  constructor(message: string, public status?: number) {
    super(message);
    this.name = "AiError";
  }
}

function env(name: string): string | undefined {
  const v = Deno.env.get(name);
  return v && v.trim() !== "" ? v : undefined;
}

function resolveProvider(): Provider {
  const pref = (env("AI_DEFAULT_PROVIDER") || "anthropic").toLowerCase();
  const hasAnthropic = !!(env("ANTHROPIC_API_KEY") || env("CLAUDE_API_KEY"));
  const hasOpenAI = !!env("OPENAI_GLOBAL_API");

  if (pref === "openai" && hasOpenAI) return "openai";
  if (pref === "anthropic" && hasAnthropic) return "anthropic";
  if (hasAnthropic) return "anthropic";
  if (hasOpenAI) return "openai";
  throw new AiError("No AI provider is configured (set ANTHROPIC_API_KEY or OPENAI_GLOBAL_API)");
}

function resolveModel(size: AiModelSize, provider: Provider): string {
  if (size === "lightweight") {
    const lw = env("LIGHTWEIGHT_AI_MODEL");
    if (lw) return lw;
  }
  const defaultModel = env("DEFAULT_AI_MODEL");
  if (defaultModel) return defaultModel;
  if (provider === "openai") return "gpt-4o-mini";
  return size === "lightweight" ? ANTHROPIC_LIGHTWEIGHT_MODEL : ANTHROPIC_DEFAULT_MODEL;
}

/** Used when DEFAULT_AI_MODEL / LIGHTWEIGHT_AI_MODEL are unset. */
export const ANTHROPIC_DEFAULT_MODEL = "claude-sonnet-5-6";
export const ANTHROPIC_LIGHTWEIGHT_MODEL = "claude-haiku-5-5";

/** Added to max_tokens on models whose thinking cannot be turned off. */
export const THINKING_HEADROOM_TOKENS = 4000;

/**
 * What a given Claude model accepts. Claude 4.6 and older take temperature,
 * an assistant prefill and a forced tool_choice, and run without thinking
 * unless asked. The current generation does not:
 *   - temperature (non-default) and prefill return a 400;
 *   - Sonnet 5.5/5.6, Opus 5.5/5.6 and Fable/Mythos 5.1+ return a 400 on a
 *     forced tool_choice ("any" / "tool"), so it is sent as "auto" plus an
 *     instruction naming the tool;
 *   - thinking is on by default and counts against max_tokens, which would
 *     truncate the small budgets the callers use (500-8000). It is switched
 *     off where the model allows it (Sonnet 5.5: "between_tools"; Haiku 5.5,
 *     Sonnet 5, Opus 5, Opus 4.7/4.8: "disabled") and kept cheap with effort
 *     "low" where it cannot be (Sonnet 5.6, Opus 5.6, Fable).
 * Unknown model ids get the most conservative current shape: no sampling
 * parameters, no prefill, no forced tool_choice, effort "low".
 */
export interface AnthropicModelProfile {
  legacy: boolean;
  forcedToolChoice: boolean;
  thinking?: Record<string, unknown>;
  effort?: "low";
  /** Server-side refusal fallback (beta server-side-fallback-2026-07-01). */
  refusalFallback: boolean;
}

export function anthropicProfile(model: string): AnthropicModelProfile {
  const m = model.toLowerCase();
  const legacy = /^claude-(3|instant|2)/.test(m) ||
    /^claude-(opus|sonnet|haiku)-4(-[0-6])?(-\d{8}|-latest)?$/.test(m);
  if (legacy) return { legacy: true, forcedToolChoice: true, refusalFallback: false };
  if (/^claude-sonnet-5-5/.test(m)) {
    return { legacy: false, forcedToolChoice: false, thinking: { type: "between_tools" }, refusalFallback: true };
  }
  // Sonnet 5.6 and Opus 5.6 cannot turn thinking off at all ("disabled" and
  // "between_tools" both 400), and reject a forced tool_choice.
  if (/^claude-(opus|sonnet)-5-[56]/.test(m)) {
    return { legacy: false, forcedToolChoice: false, effort: "low", refusalFallback: true };
  }
  if (/^claude-(fable|mythos)-/.test(m)) {
    const forced = /^claude-(fable|mythos)-5$/.test(m);
    return { legacy: false, forcedToolChoice: forced, effort: "low", refusalFallback: /-5-[12]/.test(m) };
  }
  // Haiku 5.5, Sonnet 5, Opus 5, Opus 4.7 / 4.8: thinking can be switched off.
  if (/^claude-(haiku-5-5|sonnet-5|opus-5|opus-4-[78])(-\d{8})?$/.test(m)) {
    return { legacy: false, forcedToolChoice: true, thinking: { type: "disabled" }, refusalFallback: false };
  }
  // A model id we do not know yet: send only what every current model takes.
  return { legacy: false, forcedToolChoice: false, effort: "low", refusalFallback: false };
}

function resolveTemperature(opt?: number): number {
  if (typeof opt === "number") return opt;
  const raw = env("AI_TEMPERATURE");
  if (raw) {
    const n = parseFloat(raw);
    if (!Number.isNaN(n)) return n;
  }
  return 0.7;
}

function resolveMaxRetries(): number {
  const raw = env("AI_MAX_RETRIES");
  if (raw) {
    const n = parseInt(raw, 10);
    if (!Number.isNaN(n) && n >= 0) return n;
  }
  return 2;
}

function resolveTimeoutMs(): number {
  const raw = env("AI_TIMEOUT_MS");
  if (raw) {
    const n = parseInt(raw, 10);
    if (!Number.isNaN(n) && n > 0) return n;
  }
  return 60_000;
}

function cachingEnabled(): boolean {
  return (env("AI_ENABLE_CACHING") || "false").toLowerCase() === "true";
}

async function fetchWithRetry(
  url: string,
  init: RequestInit,
  maxRetries: number,
  timeoutMs: number,
): Promise<Response> {
  let lastErr: unknown;
  for (let attempt = 0; attempt <= maxRetries; attempt++) {
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), timeoutMs);
    try {
      const res = await fetch(url, { ...init, signal: ctrl.signal });
      clearTimeout(timer);
      if (res.status === 429 || res.status >= 500) {
        if (attempt < maxRetries) {
          const backoff = Math.min(2000 * (attempt + 1), 8000);
          await new Promise((r) => setTimeout(r, backoff));
          continue;
        }
      }
      return res;
    } catch (err) {
      clearTimeout(timer);
      lastErr = err;
      if (attempt < maxRetries) {
        const backoff = Math.min(2000 * (attempt + 1), 8000);
        await new Promise((r) => setTimeout(r, backoff));
        continue;
      }
    }
  }
  throw new AiError(`AI request failed: ${lastErr instanceof Error ? lastErr.message : String(lastErr)}`);
}

/**
 * Shape the Messages API body for `model` (see anthropicProfile). Exported so
 * the per-model differences are testable without a network call.
 */
export function buildAnthropicRequest(
  opts: AiGenerateOptions,
  model: string,
  systemBlocks?: Array<Record<string, unknown>>,
): { body: Record<string, unknown>; headers: Record<string, string> } {
  const profile = anthropicProfile(model);
  const headers: Record<string, string> = {};
  const system = systemBlocks ? [...systemBlocks] : [];

  const messages: Array<{ role: string; content: string }> = opts.messages.map((m) => ({
    role: m.role,
    content: m.content,
  }));
  // Prefill is a 400 on current models; the callers that want JSON-only
  // output also pass tools or `json`, so dropping it changes no output.
  if (opts.prefill && profile.legacy) {
    messages.push({ role: "assistant", content: opts.prefill });
  }

  // Where thinking cannot be switched off it shares max_tokens with the
  // answer, so give it room above what the caller sized for the output.
  const thinkingOn = !profile.legacy && !profile.thinking;
  const wanted = opts.maxTokens ?? 4096;
  const body: Record<string, unknown> = {
    model,
    max_tokens: thinkingOn ? wanted + THINKING_HEADROOM_TOKENS : wanted,
    messages,
  };
  if (profile.legacy) body.temperature = resolveTemperature(opts.temperature);
  if (profile.thinking) body.thinking = profile.thinking;
  if (profile.effort) body.output_config = { effort: profile.effort };
  if (profile.refusalFallback) {
    body.fallbacks = "default";
    headers["anthropic-beta"] = "server-side-fallback-2026-07-01";
  }

  if (opts.tools && opts.tools.length > 0) {
    body.tools = opts.tools;
  }
  if (opts.toolChoice) {
    const forced = opts.toolChoice.type === "tool" || opts.toolChoice.type === "any";
    if (forced && !profile.forcedToolChoice) {
      body.tool_choice = { type: "auto" };
      // Appended as its own block, after the cached system prompt, so the
      // cache prefix is unchanged.
      system.push({
        type: "text",
        text: opts.toolChoice.type === "tool"
          ? `Respond only by calling the \`${opts.toolChoice.name}\` tool. Do not reply with plain text.`
          : "Respond only by calling one of the provided tools. Do not reply with plain text.",
      });
    } else {
      body.tool_choice = opts.toolChoice;
    }
  }
  if (system.length > 0) body.system = system;

  return { body, headers };
}

async function callAnthropic(opts: AiGenerateOptions): Promise<AiGenerateResult> {
  const apiKey = env("ANTHROPIC_API_KEY") || env("CLAUDE_API_KEY")!;
  const model = resolveModel(opts.modelSize ?? "default", "anthropic");
  const shouldCache = opts.cacheSystem !== false && cachingEnabled() && !!opts.system;

  const systemBlocks = opts.system
    ? [
        shouldCache
          ? { type: "text", text: opts.system, cache_control: { type: "ephemeral" } }
          : { type: "text", text: opts.system },
      ]
    : undefined;

  const { body, headers: extraHeaders } = buildAnthropicRequest(opts, model, systemBlocks);

  const res = await fetchWithRetry(
    "https://api.anthropic.com/v1/messages",
    {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "x-api-key": apiKey,
        "anthropic-version": "2023-06-01",
        ...extraHeaders,
      },
      body: JSON.stringify(body),
    },
    opts.maxRetries ?? resolveMaxRetries(),
    opts.timeoutMs ?? resolveTimeoutMs(),
  );

  if (!res.ok) {
    const text = await res.text();
    throw new AiError(`Anthropic ${res.status}: ${text.slice(0, 500)}`, res.status);
  }

  const data = await res.json();

  if (data.stop_reason === "refusal") {
    const category = data.stop_details?.category ?? "unspecified";
    throw new AiError(`Anthropic declined the request (refusal, category ${category})`);
  }

  // Prefer tool_use output when tools were specified — Anthropic returns the
  // arguments as an already-parsed object, so serializing it with JSON.stringify
  // yields valid JSON with no risk of escape errors from long HTML bodies.
  let textContent = "";
  if (Array.isArray(data.content)) {
    const toolUse = data.content.find(
      (c: { type: string; input?: unknown }) => c.type === "tool_use" && c.input !== undefined,
    );
    if (toolUse && opts.tools && opts.tools.length > 0) {
      textContent = JSON.stringify(toolUse.input);
    } else {
      textContent = data.content
        .filter((c: { type: string }) => c.type === "text")
        .map((c: { text: string }) => c.text)
        .join("");
    }
  }
  if (opts.prefill && !opts.tools && anthropicProfile(model).legacy) {
    textContent = opts.prefill + textContent;
  }

  return {
    text: textContent,
    provider: "anthropic",
    model,
    inputTokens: data.usage?.input_tokens,
    outputTokens: data.usage?.output_tokens,
    cacheCreationTokens: data.usage?.cache_creation_input_tokens,
    cacheReadTokens: data.usage?.cache_read_input_tokens,
  };
}

async function callOpenAI(opts: AiGenerateOptions): Promise<AiGenerateResult> {
  const apiKey = env("OPENAI_GLOBAL_API")!;
  const model = resolveModel(opts.modelSize ?? "default", "openai");

  const messages: Array<{ role: string; content: string }> = [];
  if (opts.system) messages.push({ role: "system", content: opts.system });
  for (const m of opts.messages) messages.push({ role: m.role, content: m.content });

  const body: Record<string, unknown> = {
    model,
    messages,
    max_tokens: opts.maxTokens ?? 4096,
    temperature: resolveTemperature(opts.temperature),
  };
  if (opts.json) body.response_format = { type: "json_object" };

  const res = await fetchWithRetry(
    "https://api.openai.com/v1/chat/completions",
    {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Authorization": `Bearer ${apiKey}`,
      },
      body: JSON.stringify(body),
    },
    opts.maxRetries ?? resolveMaxRetries(),
    opts.timeoutMs ?? resolveTimeoutMs(),
  );

  if (!res.ok) {
    const text = await res.text();
    throw new AiError(`OpenAI ${res.status}: ${text.slice(0, 500)}`, res.status);
  }

  const data = await res.json();
  const textContent = data.choices?.[0]?.message?.content ?? "";

  return {
    text: textContent,
    provider: "openai",
    model,
    inputTokens: data.usage?.prompt_tokens,
    outputTokens: data.usage?.completion_tokens,
  };
}

export async function aiGenerate(opts: AiGenerateOptions): Promise<AiGenerateResult> {
  const provider = resolveProvider();
  // `return await`, not a bare return with the async dropped: resolveProvider()
  // can throw synchronously, and callers that use .catch() rather than await
  // would miss that if this stopped being async.
  return await (provider === "anthropic" ? callAnthropic(opts) : callOpenAI(opts));
}

/** Substitute {{variable}} placeholders in a template string. */
export function renderTemplate(template: string, vars: Record<string, string>): string {
  return template.replace(/\{\{\s*([a-zA-Z0-9_]+)\s*\}\}/g, (_, name) => vars[name] ?? "");
}

/**
 * Extract the first ```json ... ``` block (if any) or parse the full text as
 * JSON. If strict parsing fails, run a repair pass for the common mistakes
 * large language models make when emitting JSON that contains long string
 * values (HTML bodies in particular):
 *   1. Trailing commas before `}` or `]`.
 *   2. Raw newlines/tabs/carriage-returns embedded inside string values
 *      (must be escaped as \n \t \r in JSON).
 *   3. Invalid `\X` escape sequences where X is not one of " \ / b f n r t u
 *      (e.g. `\<`, `\'`, `\s`) — replaced with just X.
 * If repair still fails, the original SyntaxError is re-thrown so callers
 * can inspect the position.
 */
export function extractJson<T = unknown>(text: string): T {
  const fence = text.match(/```json\s*([\s\S]*?)```/i) ?? text.match(/```\s*([\s\S]*?)```/);
  const candidate = (fence ? fence[1] : text).trim();

  try {
    return JSON.parse(candidate) as T;
  } catch (err) {
    try {
      const repaired = repairLlmJson(candidate);
      return JSON.parse(repaired) as T;
    } catch {
      throw err; // surface the original error — more informative
    }
  }
}

/** Repair the common JSON emission mistakes from LLMs. Preserves meaning. */
function repairLlmJson(input: string): string {
  // Walk the string while tracking string-literal context so we only escape
  // raw control characters that appear INSIDE string values.
  let out = "";
  let inString = false;
  let escaped = false;
  for (let i = 0; i < input.length; i++) {
    const ch = input[i];

    if (escaped) {
      // Previous char was `\` — keep the escape sequence unless it's invalid.
      const validJsonEscape = /[\"\\/bfnrtu]/.test(ch);
      if (validJsonEscape) {
        out += ch;
      } else {
        // Drop the backslash; emit the literal character.
        out = out.slice(0, -1) + ch;
      }
      escaped = false;
      continue;
    }

    if (ch === "\\") {
      out += ch;
      escaped = true;
      continue;
    }

    if (ch === '"') {
      inString = !inString;
      out += ch;
      continue;
    }

    if (inString) {
      // Re-escape raw control chars that are illegal in JSON string literals.
      if (ch === "\n") { out += "\\n"; continue; }
      if (ch === "\r") { out += "\\r"; continue; }
      if (ch === "\t") { out += "\\t"; continue; }
    }

    out += ch;
  }

  // Strip trailing commas before `}` or `]`.
  out = out.replace(/,(\s*[}\]])/g, "$1");
  return out;
}
