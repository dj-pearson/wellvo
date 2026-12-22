/** Escaped HTML, for emails and the pages their links open (TOP-012). */

export class SafeHtml {
  constructor(readonly value: string) {}
  toString(): string {
    return this.value;
  }
}

const ENTITIES: Record<string, string> = {
  "&": "&amp;",
  "<": "&lt;",
  ">": "&gt;",
  '"': "&quot;",
  "'": "&#39;",
};

export function escapeHtml(text: string): string {
  return text.replace(/[&<>"']/g, (c) => ENTITIES[c]);
}

type Value = string | number | SafeHtml | SafeHtml[] | null | undefined | false;

/**
 * Template tag that escapes every value, unless it came from this tag itself.
 * Quote attribute values.
 */
export function html(strings: TemplateStringsArray, ...values: Value[]): SafeHtml {
  let out = strings[0];
  values.forEach((v, i) => {
    if (Array.isArray(v)) out += v.join("\n");
    else if (v instanceof SafeHtml) out += v.value;
    else if (v !== null && v !== undefined && v !== false) out += escapeHtml(String(v));
    out += strings[i + 1];
  });
  return new SafeHtml(out);
}
