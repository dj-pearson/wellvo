import { assertEquals } from "std/assert/mod.ts";
import { buildCommit } from "./build-commit.ts";

const BAKED = "a".repeat(40);
const DEPLOYED = "b".repeat(40);
const read = (env: Record<string, string>) => buildCommit((name) => env[name]);

Deno.test("the commit baked into the image wins over the one Coolify sets", () => {
  assertEquals(read({ BUILD_COMMIT: BAKED, SOURCE_COMMIT: DEPLOYED }), BAKED);
});

Deno.test("an image built without the commit reports the one Coolify deployed", () => {
  assertEquals(read({ BUILD_COMMIT: "", SOURCE_COMMIT: DEPLOYED }), DEPLOYED);
});

Deno.test("no usable commit reports null", () => {
  assertEquals(read({}), null);
  assertEquals(read({ BUILD_COMMIT: "", SOURCE_COMMIT: "unknown" }), null);
});
