import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { validateEvent, type ValidationOptions } from "../lib/coop/protocol.ts";

type Example = {
  event: string; message: unknown; machine?: boolean; assignment?: ValidationOptions["assignment"];
  variants: [string, unknown, string][];
};
const fixture: ValidationOptions & { machine: ValidationOptions["binding"]; examples: Example[] } =
  JSON.parse(readFileSync(new URL("./fixtures/coop/v1.json", import.meta.url), "utf8"));
const { examples, machine, ...defaults } = fixture;

for (const example of examples) {
  test(`coop v1 ${example.event} ${example.assignment?.assignment.phase ?? ""}: 原文与单字段变体`, () => {
    const { event, message } = example;
    const options = { ...defaults, binding: example.machine ? machine : defaults.binding };
    if (example.assignment) options.assignment = example.assignment;
    for (const [path, value, code] of [["", null, "accept"] as const, ...example.variants]) {
      const input = structuredClone({ event, message, options });
      if (path) {
        const keys = path.split(".");
        const last = keys.pop()!;
        let parent: Record<string, unknown> = input;
        for (const key of keys) parent = parent[key] as Record<string, unknown>;
        parent[last] = value;
      }
      const before = structuredClone(input);
      const answer = validateEvent(input.event, input.message, input.options);
      assert.deepEqual(answer, code === "accept" ? { ok: true, code, message: before.message } : { ok: false, code }, path);
      assert.deepEqual(input, before);
    }
  });
}
