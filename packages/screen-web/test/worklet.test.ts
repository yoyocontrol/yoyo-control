import assert from "node:assert/strict";
import { test } from "node:test";
import vm from "node:vm";
import { AUDIO_WORKLET_SOURCE } from "../src/audio.js";

test("the worklet's source is a script of its own: it parses, and registers the processor the player asks for", () => {
  const registered: string[] = [];
  // what an AudioWorkletGlobalScope gives it
  const scope = { AudioWorkletProcessor: class {}, registerProcessor: (name: string) => void registered.push(name), sampleRate: 48_000, currentFrame: 0 };
  vm.runInNewContext(AUDIO_WORKLET_SOURCE, scope);
  assert.deepEqual(registered, ["yoyo-timed-ring"]);
});
