import assert from "node:assert/strict";
import { test } from "node:test";
import { volumeGain } from "../src/audio.js";

test("a volume is the slider's position: its gain is the square, clamped, and nonsense is full", () => {
  assert.equal(volumeGain(1), 1);
  assert.equal(volumeGain(0), 0);
  assert.equal(volumeGain(0.5), 0.25);
  assert.equal(volumeGain(2), 1);
  assert.equal(volumeGain(-1), 0);
  assert.equal(volumeGain(Number.NaN), 1);
});
