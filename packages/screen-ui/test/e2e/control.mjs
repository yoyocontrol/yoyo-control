// Who takes the screen, in a real browser: <yoyo-screen> on the demo's in-memory computer (demo/), in headless Chrome
// over the DevTools protocol. Checks:
//
//   1. opening never takes control (nobody holds it, the agent, another device);
//   2. while not in control the pill shows with its button — "Take Control" (nobody), "Take Over" (the agent, another
//      device) — and a click on it takes the screen with exactly one control("user"), after which the pill goes;
//   3. in full screen (a phone) the pill shows too and its button leaves full screen into control;
//   4. the first real input still takes control (a key on a desktop), but not another device's;
//   5. the explicit policy (`host.controlPolicy`): a key and a click on the picture take nothing, the pill's button
//      takes the screen, the control pill's button gives it back with one control("none"), the canvas the same node;
//   6. `immersive`: the picture alone in the page (no dock, the picture over the whole box), with a mouse the explicit
//      take and give-back work in it, its exit button leaves it and says so (`yoyo-immersive`); on a phone it is view
//      only and the pill's button leaves it into control;
//   7. `bare`: the picture and nothing else (no pill, no buttons, a click goes through and takes nothing, no sound),
//      then `bare` off on the same stream and canvas: the pill and the speaker, the sound starts; `takeControl()`
//      takes once, `bare` on again gives it back;
//   8. under a strict page policy (`?csp=1`, a host's hosted page): no violation, and the computer is heard.
//
//   npm -w packages/screen-ui run e2e:control -- [--chrome <path>] [--devtools <port>] [--port <demo's port>] [--shots <dir>]
//
// `--devtools <port>`: a Chrome already running with remote debugging there (none is started, a tab of its own is used).
//
// Needs the built dist of screen-ui and screen-web (the script builds both). `--shots` saves a PNG of each pill.

import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const arg = (name, fallback) => {
  const i = process.argv.indexOf(name);
  return i > 0 ? process.argv[i + 1] : fallback;
};
const chromePath = arg("--chrome", process.platform === "darwin" ? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" : "google-chrome");
const shots = arg("--shots", null);
const port = Number(arg("--port", 8700 + Math.floor(Math.random() * 90)));
const given = arg("--devtools", null);
const devtools = given ? Number(given) : port + 1000;

const profile = mkdtempSync(join(tmpdir(), "screen-ui-control-"));
const children = [];
const cleanup = () => {
  for (const c of children) c.kill("SIGKILL");
  rmSync(profile, { recursive: true, force: true });
};
process.on("exit", cleanup);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

children.push(spawn(process.execPath, [join(here, "..", "..", "demo", "serve.mjs")], { env: { ...process.env, PORT: String(port) }, stdio: "ignore" }));
if (!given) children.push(spawn(chromePath, ["--headless=new", `--remote-debugging-port=${devtools}`, `--user-data-dir=${profile}`, "--no-first-run", "about:blank"], { stdio: "ignore" }));

let ws;
let ownTab = null;
for (let i = 0; i < 100 && !ws; i++) {
  try {
    // a Chrome that was there already: a tab of this run's own (closed at the end)
    const page = given
      ? (ownTab = await (await fetch(`http://127.0.0.1:${devtools}/json/new?about:blank`, { method: "PUT" })).json())
      : (await (await fetch(`http://127.0.0.1:${devtools}/json/list`)).json()).find((t) => t.type === "page");
    if (page) ws = new WebSocket(page.webSocketDebuggerUrl);
  } catch {
    /* not up yet */
  }
  if (!ws) await sleep(100);
}
if (!ws) throw new Error("Chrome didn't come up");
await new Promise((r) => ws.addEventListener("open", r));
let nextId = 0;
const pending = new Map();
ws.addEventListener("message", (m) => {
  const d = JSON.parse(m.data);
  if (d.id && pending.has(d.id)) {
    pending.get(d.id)(d);
    pending.delete(d.id);
  }
});
const send = (method, params = {}) =>
  new Promise((r) => {
    const id = ++nextId;
    pending.set(id, r);
    ws.send(JSON.stringify({ id, method, params }));
  });
const evaluate = async (expression) => (await send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true })).result?.result?.value;

const failures = [];
const check = (name, ok, detail) => {
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${ok ? "" : ` ${JSON.stringify(detail)}`}`);
  if (!ok) failures.push(name);
};

/** The page on `state` (none / agent / viewer), its control requests counted. */
async function open(state, phone, more = "") {
  await send("Emulation.setTouchEmulationEnabled", { enabled: phone, maxTouchPoints: phone ? 5 : 0 });
  await send("Emulation.setDeviceMetricsOverride", phone ? { width: 390, height: 844, deviceScaleFactor: 3, mobile: true } : { width: 1280, height: 800, deviceScaleFactor: 1, mobile: false });
  await send("Page.navigate", { url: `http://localhost:${port}/?state=${state}${more}` });
  for (let i = 0; i < 50; i++) {
    if (await evaluate("!!window.demo?.screen?.backend")) break;
    await sleep(100);
  }
  await evaluate(`(() => {
    const b = demo.screen.backend;
    const set = b.setControl.bind(b);
    window.controls = [];
    b.setControl = (controller, ...rest) => (window.controls.push(controller), set(controller, ...rest));
  })()`);
  await sleep(1500);
  return state;
}
const pill = (which = ".vpill:not(.mine)") =>
  evaluate(`(() => {
    const p = demo.screen.shadowRoot.querySelector("${which}");
    const b = p?.querySelector("button");
    const r = b?.getBoundingClientRect();
    return { shown: !!p && !p.hidden, text: p?.querySelector(".name")?.textContent ?? null, button: b?.textContent ?? null,
             x: r ? r.x + r.width / 2 : 0, y: r ? r.y + r.height / 2 : 0 };
  })()`);
const state = () => evaluate(`({ controls: window.controls, controller: demo.pc.controller, device: demo.pc.controllerDevice?.id ?? null, full: demo.screen.hasAttribute("fullscreen") })`);
/** A tap (a phone: a real tap gesture, so a button gets its click) or a mouse click. */
const click = async (x, y, phone) => {
  if (phone) await send("Input.synthesizeTapGesture", { x, y, gestureSourceType: "touch" });
  else for (const type of ["mousePressed", "mouseReleased"]) await send("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
};
/** A finger down and up (no tap gesture): what the trackpad sees. */
const touch = async (x, y) => {
  await send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [{ x, y }] });
  await send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
};
const shot = async (name) => {
  if (!shots) return;
  const r = await send("Page.captureScreenshot", { format: "png" });
  writeFileSync(join(shots, `web-${name}.png`), Buffer.from(r.result.data, "base64"));
};

await send("Page.enable");
await send("Runtime.enable");

// ---- the explicit policy and the picture alone, with a mouse (before any phone: Chrome's touch emulation leaves a
// page's pointer coarse afterwards)
const key = async () => {
  await send("Input.dispatchKeyEvent", { type: "keyDown", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
  await send("Input.dispatchKeyEvent", { type: "keyUp", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
};
const look = () =>
  evaluate(`(() => {
    const r = demo.screen.shadowRoot;
    const box = (e) => { const b = e?.getBoundingClientRect(); return b ? [Math.round(b.x), Math.round(b.y), Math.round(b.width), Math.round(b.height)] : null; };
    window.canvas0 ??= r.querySelector("canvas");
    return { dock: !r.querySelector(".bar").hidden, clip: box(r.querySelector(".clip")), sameCanvas: window.canvas0 === r.querySelector("canvas"),
             immersive: demo.screen.immersive, attr: demo.screen.hasAttribute("immersive"), full: demo.screen.hasAttribute("fullscreen"),
             left: window.left ?? null, opens: demo.pc.streamsOpened ?? null };
  })()`);
for (const [s, button, immersive] of [["none", "Take Control", false], ["agent", "Take Over", false], ["agent", "Take Over", true]]) {
  const where = `desktop/${s}/explicit${immersive ? "/immersive" : ""}`;
  await open(s, false, `&policy=explicit${immersive ? "&immersive=1" : ""}`);
  const before = await look();
  // (the picture keeps its shape: it reaches the box's sides or its top and bottom; no browser full screen is asked)
  if (immersive) {
    // opened so: its pill and its exit button fade by themselves (nothing moved), and a mouse move brings them back
    await sleep(2200);
    const faded = () => evaluate(`(() => { const r = demo.screen.shadowRoot; return r.querySelector(".badges").classList.contains("faded") && r.querySelector(".fs").classList.contains("faded"); })()`);
    check(`${where}: left alone, the pill and the exit button fade`, await faded(), null);
    await send("Input.dispatchMouseEvent", { type: "mouseMoved", x: 600, y: 300 });
    await sleep(200);
    check(`${where}: a mouse move brings them back`, !(await faded()), null);
  }
  if (immersive) check(`${where}: the picture alone in the page (no dock, as large as the box takes, no full screen asked)`, !before.dock && before.attr && !before.full && (before.clip[2] >= 1270 || before.clip[3] >= 790), before);
  await key();
  const p = await pill();
  await click(640, 400, false);
  await sleep(500);
  let st = await state();
  check(`${where}: a key and a click on the picture take nothing`, st.controls.length === 0 && st.controller === s, st);
  check(`${where}: the pill says ${button}`, p.shown && p.button === button, p);
  await shot(where.replaceAll("/", "-"));
  await click(p.x, p.y, false);
  await sleep(600);
  st = await state();
  const mine = await pill(".vpill.mine");
  check(`${where}: its button takes the screen once`, st.controls.length === 1 && st.controls[0] === "user" && st.controller === "user", st);
  check(`${where}: in control the pill says so, with Stop`, mine.shown && mine.text === "You have control" && mine.button === "Stop", mine);
  await shot(`${where.replaceAll("/", "-")}-in-control`);
  await click(mine.x, mine.y, false);
  await sleep(600);
  st = await state();
  const back = await pill();
  const after = await look();
  check(`${where}: Stop gives the screen back once and the page watches again`, st.controls.length === 2 && st.controls[1] === "none" && st.controller === "none" && back.shown && back.button === "Take Control", { st, back });
  check(`${where}: the same picture through it all`, after.sameCanvas && JSON.stringify(after.clip) === JSON.stringify(before.clip) && after.dock === before.dock, { before, after });
  // the speaker beside the pill: only with the dock away; a tap on it is the sound's switch and takes nothing
  const snd = () =>
    evaluate(`(() => { const b = demo.screen.shadowRoot.querySelector(".snd"); const r = b.querySelector(".tog").getBoundingClientRect(); const v = b.querySelector(".vol");
      return { shown: !b.hidden, state: b.dataset.state ?? null, text: b.querySelector(".name").textContent, x: r.x + r.width / 2, y: r.y + r.height / 2,
               slider: !v.hidden, volume: Number(v.value), kept: localStorage.getItem("YoyoDemoAudioVolume") }; })()`);
  const s0 = await snd();
  if (!immersive) check(`${where}: the dock is there, no speaker beside the pill`, !s0.shown, s0);
  else {
    check(`${where}: the speaker beside the pill says whether the computer is heard`, s0.shown && ["heard", "quiet"].includes(s0.state) && ["Sound", "Quiet"].includes(s0.text), s0);
    await shot(`${where.replaceAll("/", "-")}-sound`);
    const before = (await state()).controls.length;
    await click(s0.x, s0.y, false);
    await sleep(400);
    const s1 = await snd();
    await click(s1.x, s1.y, false);
    await sleep(900);
    const s2 = await snd();
    check(`${where}: a tap turns the sound off, another on again, and takes nothing`, s1.state === "muted" && s1.text === "Muted" && s2.state !== "muted" && (await state()).controls.length === before, { s1, s2 });
    // its slider: there while the sound is on, gone when it is off; moved, the volume is kept for this device
    check(`${where}: the slider is there while the sound is on (full at first), and goes with it`, s0.slider && s0.volume === 100 && !s1.slider && s2.slider, { s0, s1, s2 });
    await evaluate(`(() => { const v = demo.screen.shadowRoot.querySelector(".vol"); v.value = "30"; v.dispatchEvent(new Event("input", { bubbles: true })); v.dispatchEvent(new Event("change", { bubbles: true })); })()`);
    await sleep(700);
    const s3 = await snd();
    check(`${where}: moving it sets the volume and keeps it, and takes nothing`, s3.volume === 30 && s3.kept === "0.3" && (await state()).controls.length === before, s3);
    await evaluate(`localStorage.removeItem("YoyoDemoAudioVolume")`);
  }
  if (immersive) {
    await evaluate(`demo.screen.shadowRoot.querySelector(".fs").click()`);
    await sleep(400);
    const out = await look();
    check(`${where}: its exit button leaves it and says so`, !out.immersive && !out.attr && out.dock && out.left?.on === false && out.left?.by === "exit", out);
  }
}

// the speaker hears the computer: with a tone playing it says "Sound" (the page was opened cold, so the sound starts
// at the first click on it — which, watching, takes nothing)
await open("none", false, "&policy=explicit&immersive=1&tone=1");
await click(640, 400, false);
let heard = null;
for (let i = 0; i < 16 && heard?.state !== "heard"; i++) {
  await sleep(500);
  heard = await evaluate(`(() => { const b = demo.screen.shadowRoot.querySelector(".snd"); return { shown: !b.hidden, state: b.dataset.state ?? null, text: b.querySelector(".name").textContent }; })()`);
}
check("desktop/immersive/tone: the speaker says the computer is heard", heard?.shown && heard.state === "heard" && heard.text === "Sound" && (await state()).controls.length === 0, heard);
await shot("desktop-immersive-sound-heard");
// …and the slider turns it down for real: the gain the sound plays through follows it (its square)
await evaluate(`(() => { const v = demo.screen.shadowRoot.querySelector(".vol"); v.value = "30"; v.dispatchEvent(new Event("input", { bubbles: true })); v.dispatchEvent(new Event("change", { bubbles: true })); })()`);
await sleep(500);
const gain = await evaluate(`demo.screen.session?.media?.audio?.gain?.gain.value ?? null`);
check("desktop/immersive/tone: the slider at 30 plays it at about a tenth of the gain", gain !== null && gain > 0.07 && gain < 0.11, gain);
await evaluate(`localStorage.removeItem("YoyoDemoAudioVolume")`);

// ---- `bare`: the host's own page around the picture (a call's picture), then the page in place on the same stream
await open("agent", false, "&policy=explicit&immersive=1&bare=1&tone=1");
await click(640, 400, false);
await sleep(1200);
const bareLook = () =>
  evaluate(`(() => {
    const r = demo.screen.shadowRoot;
    const seen = (e) => !!e && !e.hidden && e.getClientRects().length > 0;
    window.canvas0 ??= r.querySelector("canvas");
    return { pill: seen(r.querySelector(".vpill:not(.mine)")), fs: seen(r.querySelector(".fs")), snd: seen(r.querySelector(".snd")), dock: seen(r.querySelector(".bar")),
             through: getComputedStyle(demo.screen).pointerEvents, focus: r.activeElement?.className ?? null, sameCanvas: window.canvas0 === r.querySelector("canvas"),
             audio: demo.screen.session?.audioPlaying ?? null, opens: demo.pc.streamsOpened ?? null, frame: demo.screen.session?.hasPicture ?? false };
  })()`);
let b0 = await bareLook();
let bst = await state();
check("desktop/bare: the picture and nothing else — no pill, buttons, dock or speaker; pointers go through", b0.frame && !b0.pill && !b0.fs && !b0.dock && !b0.snd && b0.through === "none", b0);
check("desktop/bare: a click takes nothing, the keys aren't focused, no sound", bst.controls.length === 0 && bst.controller === "agent" && b0.focus !== "keys" && (b0.audio === "off" || b0.audio === null), { bst, b0 });
await shot("desktop-bare");
await evaluate(`demo.screen.bare = false`);
let b1 = null;
for (let i = 0; i < 12 && b1?.audio !== "playing"; i++) {
  await sleep(250);
  b1 = await bareLook();
}
check("desktop/bare off: the pill and the speaker on the same canvas and stream, the sound starts", b1.pill && b1.fs && b1.sameCanvas && b1.opens === b0.opens && (b1.audio === "playing" || b1.audio === "starting"), { b0, b1 });
await evaluate(`demo.screen.takeControl()`);
await sleep(600);
bst = await state();
check("desktop/takeControl(): the screen taken once", bst.controls.length === 1 && bst.controls[0] === "user" && bst.controller === "user", bst);
await evaluate(`demo.screen.bare = true`);
await sleep(600);
bst = await state();
const b2 = await bareLook();
check("desktop/bare again: control given back, the sound stops, the same stream", bst.controls.length === 2 && bst.controls[1] === "none" && b2.sameCanvas && b2.opens === b0.opens && b2.audio === "off" && !b2.pill, { bst, b2 });

// ---- under a strict page policy (a host's hosted page): nothing refused, the computer heard
await open("none", false, "&policy=explicit&immersive=1&tone=1&csp=1");
await click(640, 400, false);
let strict = null;
for (let i = 0; i < 16 && strict?.state !== "heard"; i++) {
  await sleep(500);
  strict = await evaluate(`(() => { const b = demo.screen.shadowRoot.querySelector(".snd"); return { state: b.dataset.state ?? null, violations: window.violations, policy: !!window.violations }; })()`);
}
check("desktop/strict policy: no violation and the computer is heard", strict?.state === "heard" && strict.violations.length === 0, strict);

// the first real input still takes it (a key on a desktop)
await open("none", false);
await send("Input.dispatchKeyEvent", { type: "keyDown", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
await send("Input.dispatchKeyEvent", { type: "keyUp", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
await sleep(500);
let st = await state();
check("desktop/none: a key takes the screen", st.controls.length === 1 && st.controller === "user", st);
// the desktop first (Chrome's touch emulation leaves a page's pointer coarse afterwards)
for (const [s, phone, button] of [["agent", false, "Take Over"], ["none", true, "Take Control"], ["agent", true, "Take Over"], ["viewer", true, "Take Over"]]) {
  const where = `${phone ? "phone" : "desktop"}/${s}`;
  await open(s, phone);
  let st = await state();
  check(`${where}: opening takes nothing`, st.controls.length === 0, st);
  const p = await pill();
  check(`${where}: the pill says ${button}`, p.shown && p.button === button, p);
  await shot(where.replace("/", "-"));
  await click(p.x, p.y, phone);
  await sleep(600);
  st = await state();
  check(`${where}: its button takes the screen once`, st.controls.length === 1 && st.controls[0] === "user" && st.controller === "user" && st.device !== "someone-else", st);
  const after = await pill();
  check(`${where}: in control, no pill`, !after.shown, after);
  if (phone && s === "none") await shot("phone-in-control");
}

// full screen on a phone: the pill shows, its button leaves full screen into control
await open("agent", true);
await evaluate(`demo.screen.shadowRoot.querySelector(".fs").click()`);
await sleep(400);
st = await state();
const p = await pill();
check("phone/full screen: the pill shows", st.full && p.shown && p.button === "Take Over", { st, p });
await shot("phone-fullscreen");
await click(p.x, p.y, true);
await sleep(600);
st = await state();
check("phone/full screen: its button leaves full screen into control", !st.full && st.controls.length === 1 && st.controller === "user", st);

// the picture alone on a phone: view only, the pill's button leaves it into control
await open("agent", true, "&immersive=1");
st = await state();
const ip = await pill();
let il = await look();
check("phone/immersive: the picture alone, view only, the pill shows", !il.dock && il.attr && st.controls.length === 0 && ip.shown && ip.button === "Take Over", { il, st, ip });
await click(ip.x, ip.y, true);
await sleep(600);
st = await state();
il = await look();
check("phone/immersive: its button leaves it into control and says so", !il.immersive && il.dock && st.controls.length === 1 && st.controller === "user" && il.left?.by === "control", { il, st });

// not another device's control by a touch
await open("viewer", true);
const pad = await evaluate(`(() => { const r = demo.screen.shadowRoot.querySelector(".pad").getBoundingClientRect(); return { x: r.x + r.width / 2, y: r.y + r.height / 2 }; })()`);
await touch(pad.x, pad.y);
await sleep(500);
st = await state();
check("phone/viewer: a touch on the pad doesn't take another device's control", st.controls.length === 0 && st.device === "someone-else", st);

if (ownTab) await fetch(`http://127.0.0.1:${devtools}/json/close/${ownTab.id}`).catch(() => {});
console.log(failures.length ? `${failures.length} failed` : "all passed");
process.exit(failures.length ? 1 : 0);
