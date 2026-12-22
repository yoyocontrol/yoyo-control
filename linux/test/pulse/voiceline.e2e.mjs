// GET /voice-line on Linux against a real PulseAudio (run.sh: in a container): fakecall.c is the call app, another one
// the desktop's other sound. Each test has a PulseAudio of its own and its app a name of its own: they run at the same time.
import assert from "node:assert/strict";
import { execFile, spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { request } from "node:http";
import { connect } from "node:net";
import { after, describe, test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";

const DIR = process.env.YOYO_PULSE_E2E;
const { FRAME, FrameReader, frame, jsonFrame } = await import("../../voiceline.mjs");
const TOKEN = "e".repeat(64);
const HEAR = 16_000;
const DEFAULT_SOURCE = "desktop.monitor";
let nextPort = 7400;
const started = new Set();
after(() => started.forEach((p) => p.kill("SIGKILL")));

const run = (cmd, args, env) => new Promise((resolve, reject) => execFile(cmd, args, { env, encoding: "utf8" }, (e, out, err) => (e ? reject(new Error(`${cmd} ${args.join(" ")}: ${err}`)) : resolve(out.trim()))));

async function until(what, fn, ms = 5000) {
  const t0 = performance.now();
  for (;;) {
    const v = await fn();
    if (v) return v;
    if (performance.now() - t0 > ms) throw new Error(`not in ${ms} ms: ${what}`);
    await sleep(20);
  }
}

/** The amplitude (0…1) of `hz` in s16le mono samples. */
function level(pcm, hz, rate) {
  const n = pcm.length >> 1;
  let re = 0, im = 0;
  for (let i = 0; i < n; i++) {
    const v = pcm.readInt16LE(i * 2) / 32768;
    re += v * Math.cos((2 * Math.PI * hz * i) / rate);
    im += v * Math.sin((2 * Math.PI * hz * i) / rate);
  }
  return n ? (2 * Math.hypot(re, im)) / n : 0;
}
/** `seconds` of a tone of amplitude 0.3. */
function toneOf(hz, rate, seconds) {
  const b = Buffer.alloc(Math.round(rate * seconds) * 2);
  for (let i = 0; i < b.length / 2; i++) b.writeInt16LE(Math.round(0.3 * 32767 * Math.sin((2 * Math.PI * hz * i) / rate)), i * 2);
  return b;
}

/** A computer: its PulseAudio (`sink`: a desktop with a sink, and somebody else's virtual microphone), its server. */
async function computer({ sink = true, pulse = true, display } = {}) {
  const dir = mkdtempSync("/tmp/pc-");
  mkdirSync(`${dir}/rt`, { mode: 0o700 });
  writeFileSync(`${dir}/token`, TOKEN);
  const env = { PATH: process.env.PATH, HOME: dir, XDG_RUNTIME_DIR: `${dir}/rt`, ...(display ? { DISPLAY: display } : {}) };
  const c = { dir, env, port: nextPort++, log: "" };
  c.pactl = (...a) => run("pactl", a, env);
  c.startPulse = async () => {
    c.pulse = spawn("pulseaudio", ["--daemonize=no", "--exit-idle-time=-1", "-n", "-L", "module-native-protocol-unix", "-L", "module-always-sink", "-L", "module-stream-restore", "-L", "module-rescue-streams"], { env, stdio: "ignore" });
    started.add(c.pulse);
    await until("pulseaudio", () => c.pactl("info").catch(() => null));
    if (!sink) return;
    await c.pactl("load-module", "module-null-sink", "sink_name=desktop");
    await c.pactl("load-module", "module-null-sink", "sink_name=other_out");
    await c.pactl("load-module", "module-remap-source", "source_name=other_mic", "master=other_out.monitor");
    await c.pactl("set-default-sink", "desktop");
    await c.pactl("set-default-source", DEFAULT_SOURCE);
  };
  if (pulse) await c.startPulse();
  c.modules = async () => (await c.pactl("list", "short", "modules")).split("\n").sort().join("\n");
  c.defaultSource = () => c.pactl("get-default-source");
  c.startServer = async () => {
    c.server = spawn("node", [`${DIR}/server.mjs`, "--port", String(c.port), "--token-file", `${dir}/token`], { env, stdio: ["ignore", "ignore", "pipe"] });
    started.add(c.server);
    c.server.stderr.on("data", (d) => (c.log += d));
    await until("the server", () => c.get("/status").catch(() => null), 10_000);
  };
  c.get = (path) =>
    new Promise((resolve, reject) => {
      const req = request({ host: "127.0.0.1", port: c.port, path, headers: { authorization: `Bearer ${TOKEN}` } }, (res) => {
        let s = "";
        res.on("data", (d) => (s += d));
        res.on("end", () => resolve({ status: res.statusCode, json: JSON.parse(s) }));
      });
      req.on("error", reject);
      req.end();
    });
  c.helpers = () => spawnSync("sh", ["-c", `for p in /proc/[0-9]*; do [ "$(cat $p/comm 2>/dev/null)" = yoyo-pa-voice ] && grep -qz "XDG_RUNTIME_DIR=${dir}/rt" $p/environ 2>/dev/null && basename $p; done; true`], { encoding: "utf8" }).stdout.split("\n").filter(Boolean).map(Number);
  /** A program with the fake call's code under its own name. */
  c.app = async (name, tone, ...args) => {
    await run("cp", ["/usr/local/bin/fakecall", `${dir}/${name}`]);
    const p = spawn(`${dir}/${name}`, ["--tone", String(tone), ...args], { env, stdio: ["pipe", "ignore", "inherit"] });
    started.add(p);
    p.stdin.on("error", () => {});
    p.say = (l) => p.stdin.write(`${l}\n`);
    if (pulse) await until(`${name} plays`, async () => (await c.pactl("list", "sink-inputs")).includes(`application.process.id = "${p.pid}"`));
    return p;
  };
  c.line = (query) =>
    new Promise((resolve, reject) => {
      const s = connect(c.port, "127.0.0.1");
      const reader = new FrameReader();
      const line = { json: [], heard: [], send: (b) => s.write(b), close: () => s.end(), ended: new Promise((r) => s.on("close", r)) };
      const take = (d) => {
        for (const f of reader.feed(d)) f.type === FRAME.json ? line.json.push({ at: performance.now(), ...JSON.parse(f.payload) }) : line.heard.push(f.payload);
      };
      line.got = (what, match, ms) => until(what, () => line.json.find((m) => Object.entries(match).every(([k, v]) => m[k] === v)), ms);
      let buf = Buffer.alloc(0), open = false;
      s.on("error", reject);
      s.write(`GET /voice-line${query} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer ${TOKEN}\r\nConnection: Upgrade\r\nUpgrade: yoyo-voice-line\r\n\r\n`);
      s.on("data", (d) => {
        if (open) return take(d);
        buf = Buffer.concat([buf, d]);
        const end = buf.indexOf("\r\n\r\n");
        if (end < 0) return;
        const status = Number(buf.toString("latin1", 9, 12));
        if (status !== 101) return s.on("end", () => resolve({ status, json: JSON.parse(buf.subarray(end + 4).toString()) }));
        open = true;
        line.status = status;
        take(buf.subarray(end + 4));
        resolve(line);
      });
    });
  /** What `source` carries for `ms`. */
  c.listen = async (source, ms) => {
    const p = spawn("parec", ["-d", source, "--format=s16le", "--rate=16000", "--channels=1", "--latency-msec=20"], { env });
    const out = [];
    p.stdout.on("data", (d) => out.push(d));
    await sleep(ms);
    p.kill();
    return Buffer.concat(out).subarray(HEAR / 2);
  };
  return c;
}

/** Opus packets of `GET /audio` until `stop()`, decoded to s16le mono 48 kHz. */
function watcher(c) {
  const packets = [];
  let buf = Buffer.alloc(0);
  const req = request({ host: "127.0.0.1", port: c.port, path: "/audio", headers: { authorization: `Bearer ${TOKEN}` } }, (res) =>
    res.on("data", (d) => {
      buf = Buffer.concat([buf, d]);
      for (let end; (end = buf.indexOf("\r\n\r\n")) >= 0; ) {
        const len = Number(/Content-Length: (\d+)/.exec(buf.toString("latin1", 0, end))?.[1]);
        if (buf.length < end + 4 + len + 2) break;
        const head = Buffer.alloc(2);
        head.writeUInt16LE(len);
        packets.push(Buffer.concat([head, buf.subarray(end + 4, end + 4 + len)]));
        buf = buf.subarray(end + 4 + len + 2);
      }
    }),
  );
  req.on("error", () => {});
  req.end();
  return {
    packets,
    pcm: (from, to) => spawnSync("fakecall", ["--decode"], { input: Buffer.concat(packets.slice(from, to)), maxBuffer: 1 << 28 }).stdout,
    stop: () => req.destroy(),
  };
}

const seconds = (b, from, to, rate = HEAR) => b.subarray(Math.round(from * rate) * 2, Math.round(to * rate) * 2);
const secondsFromEnd = (b, from, to) => b.subarray(b.length - Math.round(from * HEAR) * 2, b.length - Math.round(to * HEAR) * 2);
const near = (v, want, tolerance, what) => assert.ok(Math.abs(v - want) <= tolerance, `${what}: ${v.toFixed(4)}, not ${want} ± ${tolerance}`);
const APP = 8000 / 32768;
const MIC = "Yoyo Voice Microphone";

describe("a voice line over PulseAudio", { skip: DIR ? false : "test/pulse/run.sh runs it", concurrency: true }, () => {
  test("the app alone is heard, everybody still hears it; what it records is the voice; watchers hear both; marks and clear", async (t) => {
    const c = await computer();
    const call = await c.app("fakecall", 440);
    await c.app("music", 1000);
    await c.startServer();
    assert.deepEqual([(await c.get("/status")).json.features].map((f) => [f.voiceLine, f.voiceMic])[0], [true, true]);
    const w = watcher(c);
    await until("sound for the watcher", () => w.packets.length > 25);
    // (a null sink that was idle begins with a block of up to 2 s: the apps are heard at all after it)
    await until("both on the desktop", () => {
      const last = w.pcm(-25);
      return [440, 1000].every((hz) => level(last, hz, 48_000) > 0.2);
    });
    const modules = await c.modules();
    // it records before the line opens: the default, the desktop's own sound
    call.say(`rec ${c.dir}/early`);
    await until("a recording", () => existsSync(`${c.dir}/early`));
    const t0 = performance.now();
    const line = await c.line(`?app=FakeCall&mic=1&hear=${HEAR}`);
    assert.equal(line.status, 101);
    t.diagnostic(`ready after ${Math.round(performance.now() - t0)} ms`);
    const ready = await line.got("ready", { t: "ready" });
    assert.equal(line.json[0].t, "ready", "ready comes first");
    assert.deepEqual(ready.app, { id: "fakecall", pids: [call.pid] });
    assert.deepEqual(ready.mic, { device: MIC, uid: "yoyo_voice_mic", fed: true });
    const rec = await line.got("recording", { t: "recording", on: true, ours: true }, 1000);
    assert.equal(rec.device, MIC);
    assert.equal(await c.defaultSource(), "yoyo_voice_mic");
    assert.equal(await c.pactl("get-default-sink"), "desktop");

    // 3 s of the voice at 24 kHz, sent faster than it plays
    const at = w.packets.length;
    line.send(jsonFrame({ t: "rate", hz: 24_000 }));
    const say = toneOf(700, 24_000, 3);
    for (let i = 0; i < say.length; i += 9999) line.send(frame(FRAME.pcm, say.subarray(i, i + 9999)));
    line.send(jsonFrame({ t: "mark", id: "said" }));
    line.send(frame(FRAME.watchers, toneOf(1500, 24_000, 3)));
    const said = performance.now();
    const [desktop, marked] = await Promise.all([c.listen("desktop.monitor", 2000), line.got("marked", { t: "marked", id: "said" })]);
    const took = marked.at - said;
    t.diagnostic(`the mark of 3 s of voice after ${Math.round(took)} ms`);
    near(took, 3000, 250, "ms until the mark");
    await sleep(300);

    const mic = readFileSync(`${c.dir}/early`);
    const mid = secondsFromEnd(mic, 2.5, 0.8);
    near(level(mid, 700, HEAR), 0.3, 0.02, "the voice in the app's recording");
    for (const hz of [440, 1000, 1500]) near(level(mid, hz, HEAR), 0, 0.003, `${hz} Hz in the app's recording`);
    const heard = Buffer.concat(line.heard);
    const up = secondsFromEnd(heard, 2.5, 0.5);
    near(level(up, 440, HEAR), APP, 0.02, "the app's sound up the line");
    for (const hz of [700, 1000, 1500]) near(level(up, hz, HEAR), 0, 0.003, `${hz} Hz up the line`);
    assert.ok(line.heard.every((f) => f.length === (HEAR / 50) * 2), "20 ms frames");
    near(line.heard.length / ((performance.now() - ready.at) / 1000), 50, 2, "frames a second");
    near(level(desktop, 440, HEAR), APP, 0.02, "the app on the desktop, as before");
    near(level(desktop, 1000, HEAR), APP, 0.02, "the music on the desktop");
    near(level(desktop, 700, HEAR), 0, 0.003, "the voice on the desktop");
    const watched = seconds(w.pcm(at, at + 125), 0.5, 2, 48_000);
    for (const [hz, want] of [[440, APP], [1000, APP], [700, 0.3], [1500, 0.3]]) near(level(watched, hz, 48_000), want, 0.04, `${hz} Hz for the watchers`);

    // clear: silence at once, the marks waiting answered
    line.send(frame(FRAME.pcm, say));
    line.send(jsonFrame({ t: "mark", id: 7 }));
    await sleep(500);
    line.send(jsonFrame({ t: "clear" }));
    await line.got("the mark of what was cleared", { t: "marked", id: 7 }, 200);
    await sleep(700);
    near(level(secondsFromEnd(readFileSync(`${c.dir}/early`), 0.4, 0), 700, HEAR), 0, 0.003, "the voice after a clear");

    // a second microphone line: 409; one that only hears: fine
    assert.equal((await c.line("?mic=1")).status, 409);
    const other = await c.line("?app=music");
    await until("the other line hears", () => other.heard.length > 50);
    near(level(Buffer.concat(other.heard).subarray(-HEAR), 1000, HEAR), APP, 0.02, "the music, on its own line");
    other.close();

    line.json.length = 0;
    call.say("stop");
    const off = await line.got("recording off", { t: "recording", on: false }, 1000);
    assert.deepEqual([off.device, off.ours], [null, false]);
    call.kill();
    await line.got("gone", { t: "gone" }, 1500);
    line.close();
    await until("nothing left behind", async () => (await c.modules()) === modules);
    assert.equal(await c.defaultSource(), DEFAULT_SOURCE);
    w.stop();
  });

  test("a recording on another device, before the line or opened again in the middle, is on the voice's within 1 s", async (t) => {
    const c = await computer();
    const call = await c.app("reopener", 440);
    await c.startServer();
    call.say(`rec ${c.dir}/a other_mic`);
    await until("a recording", () => existsSync(`${c.dir}/a`));
    const line = await c.line("?app=reopener&mic=1");
    const first = await line.got("recording", { t: "recording", on: true, ours: true }, 1000);
    t.diagnostic(`at open: recording said ${Math.round(first.at - line.json[0].at)} ms after ready`);
    line.send(frame(FRAME.pcm, toneOf(700, HEAR, 12)));
    for (const [i, source] of ["other_mic", "desktop.monitor", "", "other_mic"].entries()) {
      line.json.length = 0;
      const t0 = performance.now();
      call.say(`rec ${c.dir}/r${i} ${source}`);
      // closed and opened: off may not be seen in between, so what counts is the sound
      await until("the voice in the new recording", () => {
        const f = `${c.dir}/r${i}`;
        return existsSync(f) && level(readFileSync(f).subarray(-HEAR / 5), 700, HEAR) > 0.25;
      }, 1000);
      t.diagnostic(`opened again on ${source || "the default"}: the voice in it after ${Math.round(performance.now() - t0)} ms (100 ms of it looked at)`);
      assert.ok(line.json.every((m) => m.t !== "recording" || !m.on || m.ours), `never another's: ${JSON.stringify(line.json)}`);
    }
    // closed for a while: off, and on again
    line.json.length = 0;
    call.say("stop");
    await line.got("off", { t: "recording", on: false }, 1000);
    const t0 = performance.now();
    call.say(`rec ${c.dir}/last other_mic`);
    const again = await line.got("on again", { t: "recording", on: true, ours: true }, 1000);
    t.diagnostic(`recording said ${Math.round(again.at - t0)} ms after the app opened it`);
    // the end: the recording goes back to the device the app had chosen
    line.close();
    await until("back on its own device", async () => {
      const id = (await c.pactl("list", "short", "sources")).split("\n").find((l) => l.includes("other_mic")).split("\t")[0];
      return (await c.pactl("list", "short", "source-outputs")).split("\n").some((l) => l.split("\t")[1] === id && l.includes("16000"));
    });
  });

  test("ended, killed, killed with its server: no module of ours stays, the default is back, others' stay", async () => {
    const c = await computer();
    const call = await c.app("survivor", 440);
    call.say(`rec ${c.dir}/a`);
    await c.startServer();
    const before = await c.modules();
    assert.match(before, /other_out/);
    const clean = async (what) => {
      await until(`${what}: the modules as before`, async () => (await c.modules()) === before);
      assert.equal(await c.defaultSource(), DEFAULT_SOURCE, what);
      await until("the state file gone", () => !existsSync(`${c.dir}/voice-line-input.txt`));
    };
    const open = async () => {
      const line = await until("a line", async () => {
        const l = await c.line("?app=survivor&mic=1");
        return l.status === 101 ? l : null;
      });
      await line.got("recording", { t: "recording", ours: true });
      assert.notEqual(await c.modules(), before);
      assert.equal(await c.defaultSource(), "yoyo_voice_mic");
      return line;
    };
    (await open()).close();
    await clean("ended");

    let line = await open();
    for (const p of c.helpers()) process.kill(p, "SIGKILL");
    await line.ended;
    await clean("the helper killed");

    line = await open();
    c.server.kill("SIGKILL");
    await clean("the server killed");

    await c.startServer();
    line = await open();
    // the server stopped first, so it sees nothing of its helper's end
    c.server.kill("SIGSTOP");
    for (const p of c.helpers()) process.kill(p, "SIGKILL");
    c.server.kill("SIGKILL");
    await sleep(300);
    assert.notEqual(await c.modules(), before, "both killed: left behind");
    await c.startServer();
    await clean("both killed, the server started again");

    // a default somebody chose while the line was open is theirs
    line = await open();
    await c.pactl("set-default-source", "other_mic");
    line.close();
    await until("the modules as before", async () => (await c.modules()) === before);
    assert.equal(await c.defaultSource(), "other_mic");
    await c.pactl("set-default-source", DEFAULT_SOURCE);

    // PulseAudio goes away under a line: it ends, saying so; the next one finds the default from before
    line = await open();
    c.pulse.kill("SIGKILL");
    await line.got("error", { t: "error" });
    await line.ended;
  });

  test("the app by its window's WM_CLASS (never mapped), or by pid=; 404 when there is none", async () => {
    const x = spawn("Xvfb", [":7", "-nolisten", "tcp"], { stdio: "ignore" });
    started.add(x);
    await until("Xvfb", () => existsSync("/tmp/.X11-unix/X7"));
    const c = await computer({ display: ":7" });
    const app = await c.app("prog-7f", 440, "--class", "Chatty");
    await c.startServer();
    const line = await c.line("?app=chatty");
    assert.equal(line.status, 101);
    assert.deepEqual((await line.got("ready", { t: "ready" })).app, { id: "Chatty", pids: [app.pid] });
    assert.equal(line.json[0].mic, null);
    await until("its sound", () => level(Buffer.concat(line.heard).subarray(-HEAR / 2), 440, HEAR) > 0.2);
    line.close();
    const byPid = await c.line(`?pid=${app.pid}&hear=48000`);
    assert.deepEqual((await byPid.got("ready", { t: "ready" })).app, { id: "prog-7f", pids: [app.pid] });
    await until("its sound", () => level(Buffer.concat(byPid.heard).subarray(-48_000), 440, 48_000) > 0.2);
    assert.equal(byPid.heard[0].length, 1920);
    byPid.close();
    const none = await c.line("?app=nobody&mic=1");
    assert.equal(none.status, 404);
    assert.match(none.json.error, /nobody/);
  });

  test("503 without PulseAudio, and for a microphone when the only output is its stand-in; features say so", async () => {
    const [none, dummy] = await Promise.all([computer({ pulse: false }), computer({ sink: false })]);
    await Promise.all([none.startServer(), dummy.startServer()]);
    const f = async (c) => (({ voiceLine, voiceMic }) => ({ voiceLine, voiceMic }))((await c.get("/status")).json.features);
    assert.deepEqual(await f(none), { voiceLine: false, voiceMic: false });
    assert.deepEqual(await f(dummy), { voiceLine: true, voiceMic: false });
    const r = await none.line("?mic=1");
    assert.equal(r.status, 503);
    assert.match(r.json.error, /no PulseAudio/);
    const d = await dummy.line("?mic=1");
    assert.equal(d.status, 503);
    assert.match(d.json.error, /auto_null/);
    assert.doesNotMatch(await dummy.modules(), /yoyo/);
  });
});
