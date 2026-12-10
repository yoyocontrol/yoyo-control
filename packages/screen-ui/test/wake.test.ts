import assert from "node:assert/strict";
import { test } from "node:test";
import { WakeKeeper, type WakeLockSource } from "../src/wake.js";

function source() {
  let asked = 0;
  const released: number[] = [];
  const dropped: (() => void)[] = [];
  let refuse = false;
  const s: WakeLockSource = {
    request: async () => {
      const n = ++asked;
      if (refuse) throw new Error("NotAllowedError");
      return { release: async () => void released.push(n), addEventListener: (_t, fn) => void dropped.push(fn) };
    },
  };
  return { s, asked: () => asked, released, dropped, refuse: (v: boolean) => (refuse = v) };
}
const settle = () => new Promise<void>((r) => setImmediate(r));

test("the display is held while wanted, asked for once, let go when not", async () => {
  const f = source();
  const k = new WakeKeeper(f.s);
  k.set(true);
  k.set(true);
  await settle();
  assert.equal(f.asked(), 1);
  assert.equal(k.held, true);
  k.set(true);
  await settle();
  assert.equal(f.asked(), 1, "held: not asked again");
  k.set(false);
  assert.equal(k.held, false);
  assert.deepEqual(f.released, [1]);
});

test("the browser takes it back when the page hides; active again, it is asked again", async () => {
  const f = source();
  const k = new WakeKeeper(f.s);
  k.set(true);
  await settle();
  f.dropped[0]!();
  assert.equal(k.held, false);
  k.set(false); // the page went to the background
  assert.deepEqual(f.released, [], "nothing of ours left to release");
  k.set(true); // and came back
  await settle();
  assert.equal(f.asked(), 2);
  assert.equal(k.held, true);
});

test("turned off while the browser was answering: the late lock is released; a refusal and no API are quiet", async () => {
  const f = source();
  const k = new WakeKeeper(f.s);
  k.set(true);
  k.set(false);
  await settle();
  assert.equal(k.held, false);
  assert.deepEqual(f.released, [1]);
  f.refuse(true);
  k.set(true);
  await settle();
  assert.equal(k.held, false);
  f.refuse(false);
  k.set(true);
  await settle();
  assert.equal(k.held, true, "a refusal does not stick");
  const none = new WakeKeeper(null);
  none.set(true);
  none.set(false);
  assert.equal(none.held, false);
});
