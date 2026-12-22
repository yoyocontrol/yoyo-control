// GET /voice-line (voiceline.mjs): the framing, the query, the watchers' mixer, and the route on the Windows platform
// with a stand-in for yoyo-winvoice.exe (and for yoyo-winaudio.exe, to see the voice mixed into /audio); Linux with one for
// yoyo-pa-voice, what is the server's own there (the real one against a real PulseAudio: pulse/run.sh).
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { request } from "node:http";
import { connect } from "node:net";
import { PassThrough, Writable } from "node:stream";
import { after, before, test } from "node:test";
import { PLATFORMS } from "../platform.mjs";
import { YoyoLinux } from "../server.mjs";
import { FRAME, FrameReader, VoiceMixer, frame, jsonFrame, resampleTo48k, voiceLineParams } from "../voiceline.mjs";
import { audioHello, audioRecord } from "./fakes.mjs";

const pcm = (samples) => {
  const b = Buffer.alloc(samples.length * 2);
  samples.forEach((v, i) => b.writeInt16LE(v, i * 2));
  return b;
};

test("frames: written and read back across any split", () => {
  const bytes = Buffer.concat([jsonFrame({ t: "rate", hz: 16000 }), frame(FRAME.pcm, pcm([1, -2, 3])), frame(FRAME.watchers, Buffer.alloc(0))]);
  const r = new FrameReader();
  const got = [];
  for (let i = 0; i < bytes.length; i += 3) got.push(...r.feed(bytes.subarray(i, i + 3)));
  assert.equal(got.length, 3);
  assert.deepEqual(JSON.parse(got[0].payload), { t: "rate", hz: 16000 });
  assert.equal(got[1].type, FRAME.pcm);
  assert.equal(got[1].payload.readInt16LE(2), -2);
  assert.equal(got[2].payload.length, 0);
  assert.throws(() => new FrameReader(10).feed(frame(1, Buffer.alloc(11))), /a frame of 11 bytes/);
});

test("the query: app, mic, hear", () => {
  const p = (q) => voiceLineParams(new URL(`http://x/voice-line?${q}`));
  assert.deepEqual(p(""), { app: null, pid: null, mic: false, hear: 16000 });
  assert.deepEqual(p("app=Zoom&mic=1&hear=24000"), { app: "Zoom", pid: null, mic: true, hear: 24000 });
  assert.deepEqual(p("app=%E5%BE%AE%E4%BF%A1.exe&mic=0"), { app: "微信.exe", pid: null, mic: false, hear: 16000 });
  assert.deepEqual(p("pid=4242"), { app: null, pid: 4242, mic: false, hear: 16000 });
  for (const bad of ["app=", "mic=yes", "hear=7999", "hear=48001", "hear=11025", "hear=abc", "pid=0", "pid=-3", "pid=1.5", "pid=12&app=Zoom"]) assert.throws(() => p(bad), (e) => e.status === 400, bad);
});

test("resampleTo48k: 16 kHz is three times as many samples, continuous across chunks; 48 kHz passes", () => {
  const st = {};
  const a = resampleTo48k(pcm([0, 300, 600, 900]), 16000, st);
  const b = resampleTo48k(pcm([1200, 1500]), 16000, st);
  const all = [...a, ...b];
  // a ramp stays a ramp (100 a sample at 48 kHz)
  for (let i = 1; i < all.length; i++) assert.equal(all[i] - all[i - 1], 100, `at ${i}`);
  assert.equal(all.length, 15);
  assert.deepEqual([...resampleTo48k(pcm([5, 6]), 48000, {})], [5, 6]);
});

test("resampleTo48k: any rate in chunks of any size never reads before a chunk (a float position just under −1)", () => {
  for (const rate of [8000, 11025, 16000, 22050, 24000, 44100]) {
    const st = {};
    let total = 0;
    for (let k = 1; k < 400; k++) total += resampleTo48k(pcm(new Array((k * 7) % 61 + 1).fill(100)), rate, st).length;
    assert.ok(total > 0);
  }
});

test("the mixer: a lead ahead, then real time; lines summed; marks of a mic-less line when its voice went; clear", () => {
  let now = 0;
  const out = [];
  const marked = [];
  const m = new VoiceMixer({ sink: (b) => out.push(b), now: () => now, tickMs: 1e9, leadMs: 60 });
  const a = m.add({ onMarked: (id) => marked.push(id) });
  const b = m.add();
  a.rate(48000);
  b.rate(48000);
  a.voice(pcm(new Array(9600).fill(1000))); // 200 ms
  a.mark(7);
  b.watchers(pcm(new Array(4800).fill(500))); // 100 ms
  // the first tick: the lead, 60 ms
  m.tick();
  assert.equal(out.length, 1);
  assert.equal(out[0].length / 2, 2880);
  assert.ok(Math.abs(out[0].readInt16LE(0) - 1500) <= 1);
  now = 100;
  m.tick();
  assert.equal(out.reduce((n, o) => n + o.length / 2, 0), 2880 + 4800);
  // after b's 100 ms only a's voice
  assert.ok(Math.abs(out[1].readInt16LE(out[1].length - 2) - 1000) <= 1);
  assert.deepEqual(marked, []);
  now = 140;
  m.tick();
  assert.deepEqual(marked, [7], "all of a's 200 ms went out (60 ms ahead)");
  // clear: the queued voice and its marks go
  a.voice(pcm(new Array(48000).fill(1000)));
  a.mark(8);
  a.clear();
  assert.deepEqual(marked, [7, 8], "a clear answers the marks waiting");
  now = 1000;
  m.tick();
  assert.deepEqual(marked, [7, 8]);
  m.close();
});

// ---- the route

/** yoyo-winvoice.exe stand-in: the frames of winvoice.c on its stdin / stdout. */
const voiceHelpers = [];
function fakeVoiceHelper(args) {
  const p = new EventEmitter();
  p.args = args;
  p.stdout = new PassThrough();
  p.stderr = new PassThrough();
  p.exitCode = null;
  p.signalCode = null;
  p.got = [];
  const reader = new FrameReader();
  const app = args.includes("--app") ? args[args.indexOf("--app") + 1] : null;
  const mic = args.includes("--mic");
  const say = (obj) => p.stdout.write(jsonFrame(obj));
  if (args.includes("--probe")) {
    setImmediate(() => {
      p.stdout.write('{"loopback":true,"cable":true}\n');
      p.exit(0);
    });
  }
  p.exit = (code = 0) => {
    if (p.exitCode !== null) return;
    p.exitCode = code;
    p.stdout.end();
    setImmediate(() => (p.emit("exit", code, null), p.emit("close", code, null)));
  };
  p.kill = () => (p.exit(1), true);
  p.stdin = new Writable({
    write(chunk, _e, cb) {
      for (const f of reader.feed(chunk)) {
        p.got.push(f);
        const msg = f.type === FRAME.json ? JSON.parse(f.payload) : null;
        if (msg?.t === "mark") say({ t: "marked", id: msg.id });
      }
      cb();
    },
    final(cb) {
      cb();
      p.exit(0);
    },
  });
  voiceHelpers.push(p);
  if (!args.includes("--probe")) setImmediate(() => {
    if (app === "nope") {
      say({ t: "error", error: "no running app is called nope", status: 404 });
      return p.exit(1);
    }
    if (mic && process.env.FAKE_NO_CABLE) {
      say({ t: "error", error: "no virtual microphone", status: 503 });
      return p.exit(1);
    }
    say({ t: "ready", app: app ? { id: app, pids: [4242] } : null, mic: mic ? { device: "CABLE Output (VB-Audio Virtual Cable)", uid: "{0.0.1.00000000}.{x}", fed: true } : null });
    if (app) {
      say({ t: "recording", on: true, device: "CABLE Output (VB-Audio Virtual Cable)", ours: true });
      p.stdout.write(frame(FRAME.pcm, pcm(new Array(320).fill(77))));
    }
  });
  return p;
}

/** yoyo-winaudio.exe stand-in: hello, a packet every 20 ms, the 'M' records on its stdin kept. */
const audioHelpers = [];
function fakeAudioHelper(args) {
  const p = new EventEmitter();
  p.stdout = new PassThrough();
  p.stderr = new PassThrough();
  p.exitCode = null;
  p.mixed = [];
  let buf = Buffer.alloc(0);
  p.exit = (code = 0) => {
    if (p.exitCode !== null) return;
    p.exitCode = code;
    clearInterval(timer);
    p.stdout.end();
    setImmediate(() => p.emit("exit", code, null));
  };
  p.kill = () => (p.exit(0), true);
  p.stdin = new Writable({
    write(chunk, _e, cb) {
      buf = Buffer.concat([buf, chunk]);
      while (buf.length >= 5 && buf.length >= 5 + buf.readUInt32BE(1)) {
        const len = buf.readUInt32BE(1);
        if (buf[0] === 0x4d) p.mixed.push(Buffer.from(buf.subarray(5, 5 + len)));
        buf = buf.subarray(5 + len);
      }
      cb();
    },
    final(cb) {
      cb();
      p.exit(0);
    },
  });
  setImmediate(() => p.stdout.write(audioHello()));
  const timer = args.includes("--probe") ? null : setInterval(() => p.stdout.write(audioRecord({ time: Date.now() })), 20);
  if (args.includes("--probe")) setImmediate(() => p.exit(0));
  else audioHelpers.push(p);
  return p;
}

/** yoyo-pa-voice's stand-in: the same frames; `noPulse`, and `--restore` runs until `finish()` when `slowRestore`. */
const pulse = { noPulse: false, slowRestore: false, restores: [], probes: [] };
function fakeLinuxHelper(args) {
  if (args.includes("--restore")) {
    const p = new EventEmitter();
    p.stderr = new PassThrough();
    p.kill = () => true;
    p.args = args;
    p.finish = () => p.emit("exit", 0, null);
    pulse.restores.push(p);
    if (!pulse.slowRestore) setImmediate(p.finish);
    return p;
  }
  if (args.includes("--probe") || pulse.noPulse) {
    const p = new EventEmitter();
    p.stdin = new PassThrough();
    p.stdout = new PassThrough();
    p.stderr = new PassThrough();
    p.kill = () => true;
    if (args.includes("--probe")) pulse.probes.push(args);
    p.stdout.write(args.includes("--probe") ? '{"loopback":true,"cable":true,"server":"0badcafe"}\n' : jsonFrame({ t: "error", error: "no PulseAudio here", status: 503 }));
    setImmediate(() => (p.emit("exit", 0, null), setImmediate(() => p.emit("close", 0, null))));
    return p;
  }
  return fakeVoiceHelper(args);
}

const spawn = (path, args) => {
  const file = path.split(/[\\/]/).pop();
  if (file === "yoyo-winvoice.exe") return fakeVoiceHelper(args);
  if (file === "yoyo-pa-voice") return fakeLinuxHelper(args);
  if (file === "yoyo-winaudio.exe" || file === "yoyo-pa-opus") return fakeAudioHelper(args);
  throw new Error(`unexpected spawn ${path}`);
};

const TOKEN = "v".repeat(64);
const logs = [];
const svc = new YoyoLinux({ token: TOKEN, platform: PLATFORMS.windows, spawnFn: spawn, logLine: (l) => logs.push(l), stateDir: "/nonexistent-dir", audioLingerMs: 50 });
const linux = new YoyoLinux({ token: TOKEN, platform: PLATFORMS.linux, spawnFn: spawn, logLine: () => {}, stateDir: "/nonexistent-dir", audioLingerMs: 50 });
let port, linuxPort;
before(async () => {
  port = (await svc.listen(0, "127.0.0.1")).port;
  linuxPort = (await linux.listen(0, "127.0.0.1")).port;
});
after(() => {
  svc.close();
  linux.close();
});

/** Opens a line: `{ status, json }` for an HTTP answer, or `{ status: 101, frames, send, close, next }`. */
function openLine(query, { token = TOKEN, p = port, upgrade = "yoyo-voice-line" } = {}) {
  return new Promise((resolve, reject) => {
    const s = connect(p, "127.0.0.1");
    let buf = Buffer.alloc(0);
    let line = null;
    const waiting = [];
    const frames = [];
    const reader = new FrameReader();
    const deliver = () => {
      while (waiting.length && frames.length) waiting.shift()(frames.shift());
    };
    s.on("error", reject);
    s.write(`GET /voice-line${query} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer ${token}\r\nConnection: Upgrade\r\nUpgrade: ${upgrade}\r\n\r\n`);
    s.on("data", (d) => {
      if (line) {
        frames.push(...reader.feed(d));
        return deliver();
      }
      buf = Buffer.concat([buf, d]);
      const end = buf.indexOf("\r\n\r\n");
      if (end < 0) return;
      const head = buf.subarray(0, end).toString();
      const status = Number(head.split(" ")[1]);
      const rest = buf.subarray(end + 4);
      if (status !== 101) {
        s.on("end", () => resolve({ status, head, json: JSON.parse(rest.toString() || "null") }));
        return;
      }
      line = {
        status,
        head,
        send: (b) => s.write(b),
        close: () => s.end(),
        ended: new Promise((r) => s.on("close", r)),
        /** The next frame (JSON parsed), skipping PCM unless `pcm`. */
        next: async ({ pcm: wantPcm = false } = {}) => {
          for (;;) {
            const f = await new Promise((r) => {
              waiting.push(r);
              deliver();
            });
            if (f.type === FRAME.json) return JSON.parse(f.payload);
            if (wantPcm) return f;
          }
        },
      };
      frames.push(...reader.feed(rest));
      resolve(line);
    });
  });
}

function call(path, p = port) {
  return new Promise((resolve, reject) => {
    const req = request({ host: "127.0.0.1", port: p, path, headers: { authorization: `Bearer ${TOKEN}` } }, (res) => {
      const chunks = [];
      res.on("data", (c) => chunks.push(c));
      res.on("end", () => resolve({ status: res.statusCode, json: JSON.parse(Buffer.concat(chunks).toString() || "null") }));
    });
    req.on("error", reject);
    req.end();
  });
}

test("refused before the upgrade: 401 without the token, 400 for a bad query or upgrade, 404 an unknown app, 503 without PulseAudio", async () => {
  assert.equal((await openLine("", { token: "x".repeat(64) })).status, 401);
  assert.equal((await openLine("?hear=5")).status, 400);
  assert.equal((await openLine("", { upgrade: "websocket" })).status, 400);
  const r = await openLine("?app=nope&mic=1");
  assert.equal(r.status, 404);
  assert.match(r.json.error, /nope/);
  pulse.noPulse = true;
  const l = await openLine("?app=Zoom", { p: linuxPort });
  pulse.noPulse = false;
  assert.equal(l.status, 503);
  assert.match(l.json.error, /PulseAudio/);
  assert.equal((await call("/voice-line")).status, 426);
  assert.equal((await call("/voice-line", linuxPort)).status, 426);
});

test("a line on an app with the microphone: ready, recording, the app's sound up, the voice down to the helper, marks from it, closed ends it", async () => {
  const before = voiceHelpers.length;
  const line = await openLine("?app=Zoom&mic=1&hear=16000");
  assert.equal(line.status, 101);
  const h = voiceHelpers[before];
  assert.deepEqual(h.args, ["--app", "Zoom", "--hear", "16000", "--mic", "--state", "/nonexistent-dir/voice-line-input.txt"]);
  assert.deepEqual(await line.next(), { t: "ready", app: { id: "Zoom", pids: [4242] }, mic: { device: "CABLE Output (VB-Audio Virtual Cable)", uid: "{0.0.1.00000000}.{x}", fed: true } });
  assert.deepEqual(await line.next(), { t: "recording", on: true, device: "CABLE Output (VB-Audio Virtual Cable)", ours: true });
  const up = await line.next({ pcm: true });
  assert.equal(up.type, FRAME.pcm);
  assert.equal(up.payload.length, 640);
  assert.equal(up.payload.readInt16LE(0), 77);
  line.send(jsonFrame({ t: "rate", hz: 24000 }));
  line.send(frame(FRAME.pcm, pcm([1, 2, 3, 4])));
  line.send(jsonFrame({ t: "mark", id: "s1" }));
  assert.deepEqual(await line.next(), { t: "marked", id: "s1" }, "the client's id back (the helper had a number of its own)");
  line.send(jsonFrame({ t: "mark", id: 9 }));
  assert.deepEqual(await line.next(), { t: "marked", id: 9 });
  assert.deepEqual(
    h.got.map((f) => (f.type === FRAME.json ? JSON.parse(f.payload) : f.payload.length)),
    [{ t: "rate", hz: 24000 }, 8, { t: "mark", id: 1 }, { t: "mark", id: 2 }],
  );
  // a second line may not take the microphone; one without it may open
  assert.equal((await openLine("?mic=1")).status, 409);
  const other = await openLine("?app=Zoom");
  assert.equal(other.status, 101);
  assert.equal((await other.next()).mic, null);
  other.close();
  line.close();
  await new Promise((r) => h.once("exit", r));
  await new Promise((r) => setImmediate(r));
  // the microphone is free once its helper ended
  const again = await openLine("?mic=1");
  assert.equal(again.status, 101);
  assert.deepEqual(await again.next(), { t: "ready", app: null, mic: { device: "CABLE Output (VB-Audio Virtual Cable)", uid: "{0.0.1.00000000}.{x}", fed: true } });
  again.close();
  await again.ended;
});

test("a line with neither app nor microphone: no helper; its voice and watchers' sound mixed into /audio; its marks timed here", async () => {
  const helpersBefore = voiceHelpers.length;
  // a watcher: /audio runs its capture
  const watcher = request({ host: "127.0.0.1", port, path: "/audio", headers: { authorization: `Bearer ${TOKEN}` } });
  const watching = new Promise((r) => watcher.on("response", r));
  watcher.end();
  const res = await watching;
  res.resume();
  const audio = audioHelpers.at(-1);
  const line = await openLine("");
  assert.equal(line.status, 101);
  assert.deepEqual(await line.next(), { t: "ready", app: null, mic: null });
  assert.equal(voiceHelpers.length, helpersBefore, "no helper for a line that only speaks to the watchers");
  line.send(jsonFrame({ t: "rate", hz: 16000 }));
  line.send(frame(FRAME.pcm, pcm(new Array(1600).fill(8000)))); // 100 ms
  line.send(frame(FRAME.watchers, pcm(new Array(1600).fill(4000))));
  line.send(jsonFrame({ t: "mark", id: 1 }));
  const t0 = Date.now();
  assert.deepEqual(await line.next(), { t: "marked", id: 1 });
  const took = Date.now() - t0;
  assert.ok(took >= 20 && took < 1000, `the mark after ${took} ms (100 ms of voice, 60 ms ahead)`);
  const mixed = Buffer.concat(audio.mixed);
  assert.ok(mixed.length / 2 >= 4800, `${mixed.length / 2} samples mixed in`);
  // the voice, and both together while both played: 8000 + 4000 (s16 at 48 kHz)
  const values = new Set(Array.from({ length: mixed.length / 2 }, (_, i) => Math.round(mixed.readInt16LE(i * 2) / 100) * 100));
  assert.ok(values.has(8000) || values.has(12000), [...values].join(","));
  assert.ok(values.has(12000), [...values].join(","));
  // a clear answers the marks waiting
  line.send(frame(FRAME.pcm, pcm(new Array(16000).fill(8000))));
  line.send(jsonFrame({ t: "mark", id: "later" }));
  line.send(jsonFrame({ t: "clear" }));
  assert.deepEqual(await line.next(), { t: "marked", id: "later" });
  // an unknown `t` is skipped; a rate out of range is an error, and the line goes on
  line.send(jsonFrame({ t: "nope" }));
  line.send(jsonFrame({ t: "rate", hz: 5 }));
  assert.match((await line.next()).error, /rate/);
  line.close();
  watcher.destroy();
});

test("pid= instead of app=: the helper is told the process", async () => {
  const before = voiceHelpers.length;
  const line = await openLine("?pid=4242&hear=8000");
  assert.equal(line.status, 101);
  assert.deepEqual(voiceHelpers[before].args, ["--pid", "4242", "--hear", "8000"]);
  line.close();
  await line.ended;
});

test("/status.features: voiceLine and voiceMic from the helper's probe; Linux names the PulseAudio that said yes", async () => {
  for (const p of [port, linuxPort]) {
    const { features } = (await call("/status", p)).json;
    assert.equal(features.voiceLine, true);
    assert.equal(features.voiceMic, true);
  }
  linux.voiceLines.probed = null;
  await call("/status", linuxPort);
  assert.deepEqual(pulse.probes, [["--probe"], ["--probe", "--server", "0badcafe"]]);
});

test("Linux: the same line; what a dead one left is looked for at start and after a helper that was killed, and a new one waits for that", async () => {
  assert.deepEqual(pulse.restores.map((r) => r.args), [["--restore", "--state", "/nonexistent-dir/voice-line-input.txt"]], "at start, state file or not");
  const line = await openLine("?app=Zoom&mic=1", { p: linuxPort });
  assert.equal(line.status, 101);
  assert.equal((await line.next()).t, "ready");
  const h = voiceHelpers.at(-1);
  assert.deepEqual(h.args, ["--app", "Zoom", "--hear", "16000", "--mic", "--state", "/nonexistent-dir/voice-line-input.txt"]);
  // the watchers' copy: into yoyo-pa-opus
  const watcher = request({ host: "127.0.0.1", port: linuxPort, path: "/audio", headers: { authorization: `Bearer ${TOKEN}` } });
  const watching = new Promise((r) => watcher.on("response", r));
  watcher.end();
  (await watching).resume();
  const audio = audioHelpers.at(-1);
  line.send(frame(FRAME.pcm, pcm(new Array(1600).fill(8000))));
  for (let i = 0; i < 100 && !audio.mixed.length; i++) await new Promise((r) => setTimeout(r, 10));
  assert.ok(audio.mixed.length > 0);
  watcher.destroy();

  pulse.slowRestore = true;
  h.exitCode = 1;
  h.stdout.end();
  h.emit("exit", null, "SIGKILL");
  h.emit("close", null, "SIGKILL");
  await line.ended;
  assert.equal(pulse.restores.length, 2);
  const helpers = voiceHelpers.length;
  const next = openLine("?mic=1", { p: linuxPort });
  await new Promise((r) => setTimeout(r, 50));
  assert.equal(voiceHelpers.length, helpers, "no new helper while the old one's modules go");
  pulse.restores[1].finish();
  const again = await next;
  assert.equal(again.status, 101);
  again.close();
  await again.ended;
  await new Promise((r) => setImmediate(() => setImmediate(r)));
  assert.equal(pulse.restores.length, 2, "one that ended by itself cleaned up itself");
});

test("a helper that cannot start: 503 every time, never a microphone taken by nobody", async () => {
  const none = new YoyoLinux({ token: TOKEN, platform: PLATFORMS.linux, voiceHelper: "/nonexistent-dir/yoyo-pa-voice", logLine: () => {}, stateDir: "/nonexistent-dir" });
  for (let i = 0; i < 2; i++) await assert.rejects(none.voiceLines.open({ app: null, mic: true, hear: 16_000 }), (e) => e.status === 503 && /cannot start/.test(e.message));
  assert.deepEqual(await none.voiceLines.features(), { voiceLine: false, voiceMic: false });
  none.close();
});
