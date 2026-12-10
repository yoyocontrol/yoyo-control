import assert from "node:assert/strict";
import { test } from "node:test";
import type { ControlDevice } from "@yoyocontrol/screen-web";

// a few DOM bits the picture's elements touch (no browser here): enough to make them, never drawn
const node = (): Record<string, unknown> => ({
  style: { setProperty() {} },
  hidden: false,
  className: "",
  append() {},
  remove() {},
  insertBefore() {},
  setAttribute() {},
  getAttribute: () => null,
  hasAttribute: () => false,
  removeAttribute() {},
  addEventListener() {},
  animate() {},
});
(globalThis as Record<string, unknown>).document = { createElement: node, visibilityState: "visible" };

const { YoyoScreenSession, containRect } = await import("../src/headless.js");
type Status = import("../src/contracts.js").ScreenStatus;
type Backend = import("../src/contracts.js").ScreenBackend;
type Notice = import("../src/screen-session.js").ScreenNotice;

const me: ControlDevice = { id: "this-device", name: "Test" };

/** A computer with its status and control in memory; the stream never answers (nothing is decoded here). */
function computer(controller: Status["controller"] = "none", device: ControlDevice | null = null) {
  const calls: string[] = [];
  let st: Status = { available: true, screenRecording: true, accessibility: true, displays: [{ id: 1, width: 1440, height: 900, scale: 2, main: true }], controller, controllerDevice: device };
  const backend: Backend = {
    cacheScope: `t${Math.random()}`,
    status: async () => st,
    transport: () => ({ fetch: () => new Promise<Response>(() => {}) }),
    setControl: async (c, _route, dev) => {
      calls.push(c);
      st = { ...st, controller: c === "user" ? "user" : "none", controllerDevice: c === "user" ? dev : null, controllerSince: Date.now() };
      return st;
    },
    input: async (i) => void calls.push(`input:${i.type}`),
  };
  return { backend, calls, set: (s: Partial<Status>) => (st = { ...st, ...s }) };
}

async function started(backend: Backend, policy: "input" | "explicit") {
  const s = new YoyoScreenSession(backend, { controlPolicy: policy, deviceId: me.id, deviceName: me.name, followsPage: false, keepAwake: false });
  const notices: Notice[] = [];
  s.onNotice((n) => notices.push(n));
  s.start();
  for (let i = 0; i < 20 && !s.status; i++) await new Promise((r) => setTimeout(r, 5));
  return { s, notices };
}

test("the headless entry registers no elements and pulls in no view", async () => {
  assert.equal((globalThis as { customElements?: unknown }).customElements, undefined);
  const mod = await import("../src/headless.js");
  assert.ok(!("YoyoScreenElement" in mod), "no <yoyo-screen> in the headless entry");
  assert.ok(!("LoupeView" in mod), "no WebGL loupe view either");
});

test("explicit: an input without control is dropped (nudge); only takeControl() takes, releaseControl() gives back", async () => {
  const pc = computer("agent");
  const { s, notices } = await started(pc.backend, "explicit");
  assert.equal(s.role.t, "agent");
  assert.equal(s.controlling, false);
  assert.equal(s.requestInput(), "nudge");
  assert.deepEqual(notices.map((n) => n.t), ["nudge"]);
  assert.deepEqual(pc.calls, [], "no take from an input");
  await s.takeControl();
  assert.deepEqual(pc.calls, ["user"]);
  assert.equal(s.controlling, true);
  assert.equal(s.role.t, "me");
  assert.ok(notices.some((n) => n.t === "took" && !n.byInput));
  await s.takeControl();
  assert.deepEqual(pc.calls, ["user"], "taking twice takes once");
  s.releaseControl();
  assert.deepEqual(pc.calls, ["user", "none"]);
  assert.equal(s.controlling, false);
  s.stop();
});

test("input policy: the first real input takes the screen and then goes; another device's control is only taken by the button", async () => {
  const pc = computer("none");
  const { s, notices } = await started(pc.backend, "input");
  let went = false;
  assert.equal(s.requestInput(() => (went = true)), "take");
  for (let i = 0; i < 20 && !went; i++) await new Promise((r) => setTimeout(r, 5));
  assert.equal(went, true);
  assert.deepEqual(pc.calls, ["user"]);
  assert.ok(notices.some((n) => n.t === "took" && n.byInput));
  s.stop();
  assert.deepEqual(pc.calls, ["user", "none"], "stopping gives back what this session took");

  const other = computer("user", { id: "phone", name: "Mia's iPhone" });
  const o = await started(other.backend, "input");
  assert.deepEqual(o.s.role, { t: "other", name: "Mia's iPhone" });
  assert.equal(o.s.requestInput(), "nudge");
  assert.deepEqual(other.calls, []);
  await o.s.takeControl();
  assert.deepEqual(other.calls, ["user"]);
  o.s.stop();
});

test("view only gives back what the session took; a take asked before the status goes once it comes", async () => {
  const pc = computer("none");
  const s = new YoyoScreenSession(pc.backend, { controlPolicy: "explicit", deviceId: me.id, followsPage: false, keepAwake: false });
  void s.takeControl();
  s.start();
  for (let i = 0; i < 40 && !s.controlling; i++) await new Promise((r) => setTimeout(r, 5));
  assert.deepEqual(pc.calls, ["user"]);
  const changes: string[] = [];
  s.subscribe((c) => changes.push(c));
  s.viewOnly = true;
  assert.deepEqual(pc.calls, ["user", "none"]);
  assert.equal(s.canTake, false);
  assert.ok(changes.includes("control"));
  s.stop();
});

test("another device taking over says so once, with its name", async () => {
  const pc = computer("none");
  const { s, notices } = await started(pc.backend, "explicit");
  await s.takeControl();
  pc.set({ controller: "user", controllerDevice: { id: "phone", name: "Mia's iPhone" }, controllerSince: Date.now() + 1000 });
  await s.refreshStatus();
  assert.deepEqual(notices.filter((n) => n.t === "tookOver"), [{ t: "tookOver", name: "Mia's iPhone" }]);
  assert.equal(s.controlling, false);
  s.stop();
});

test("the picture fits its box: centred, the box's leftover on two sides", () => {
  assert.deepEqual(containRect({ width: 1000, height: 1000 }, 1.6), { x: 0, y: 187.5, width: 1000, height: 625 });
  assert.deepEqual(containRect({ width: 776, height: 300 }, 1.6), { x: 148, y: 0, width: 480, height: 300 });
});

test("\"control\" is said when who controls changes, not at every status; a stopped session starts knowing nothing", async () => {
  const pc = computer("agent");
  const { s } = await started(pc.backend, "explicit");
  const said: string[] = [];
  s.subscribe((c) => said.push(c));
  await s.refreshStatus();
  await s.refreshStatus();
  assert.equal(said.filter((c) => c === "control").length, 0, "the same holder twice: nothing to say");
  assert.equal(said.filter((c) => c === "status").length, 2);
  pc.set({ controller: "none" });
  await s.refreshStatus();
  assert.equal(said.filter((c) => c === "control").length, 1);
  s.stop();
  assert.equal(s.status, null);
  assert.equal(s.role.t, "free");
});
