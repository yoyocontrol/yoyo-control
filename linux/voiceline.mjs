// GET /voice-line (docs/LOCAL-API.md「语音线路」): a program on this computer talks inside another app's voice call —
// it hears that one app, speaks into a microphone the app records, and is told when the app starts or stops recording
// a microphone (a call picked up / ended). Local API only (the token's holder, never a paired phone): the request is an
// HTTP upgrade (`Upgrade: yoyo-voice-line`), then the raw socket carries frames both ways, `[u8 type][u32 BE length]
// [payload]`: 1 = JSON, 2 = PCM s16le mono (the voice down, the app's sound up), 3 = PCM s16le mono down, only for the
// people watching the screen (`/audio`).
//
// Windows: `yoyo-winvoice.exe` (windows/winvoice.c) does the app's half — process loopback, the virtual cable, the
// default recording device, the app's capture sessions — and speaks the same frames on its stdin / stdout; this file
// opens and relays it, and mixes every line's voice into what `/audio` sends (the audio helper's 'M' records:
// `VoiceMixer`). Linux: `yoyo-pa-voice` (pa-voice.c), the same frames over PulseAudio — each of the app's streams heard by
// itself, a virtual microphone made for the line, the app's recordings moved to it; 503 without PulseAudio.
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";

export const VOICE = Object.freeze({
  /** The rate the watchers' copy is mixed at (the `/audio` capture's). */
  mixRate: 48_000,
  /** The watchers' copy is sent this far ahead of real time, so the audio helper's queue rides over the timers' jitter. */
  leadMs: 60,
  tickMs: 10,
  /** A line's voice waiting for the watchers, at most (the rest is dropped). */
  maxQueueSeconds: 120,
  /** The longest frame either way (longer: an `error`, and the line ends). */
  maxFrame: 4 << 20,
  /** The rate of the PCM down until a `rate` comes. */
  defaultHz: 16_000,
  /** How long the helper may take to say `ready` or `error`. */
  openTimeoutMs: 10_000,
  rateMin: 8000,
  rateMax: 48_000,
});

export const FRAME = Object.freeze({ json: 1, pcm: 2, watchers: 3 });

/** An HTTP status for the request (before the 101). */
export class VoiceLineError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

/** One frame: `[type][u32 BE length][payload]`. */
export function frame(type, payload) {
  const body = typeof payload === "string" ? Buffer.from(payload) : payload;
  const head = Buffer.alloc(5);
  head[0] = type;
  head.writeUInt32BE(body.length, 1);
  return Buffer.concat([head, body]);
}

export const jsonFrame = (obj) => frame(FRAME.json, JSON.stringify(obj));

/** Frames out of a byte stream; throws on one longer than `max`. */
export class FrameReader {
  constructor(max = VOICE.maxFrame) {
    this.max = max;
    this.buf = Buffer.alloc(0);
  }

  feed(chunk) {
    this.buf = this.buf.length ? Buffer.concat([this.buf, chunk]) : chunk;
    const out = [];
    while (this.buf.length >= 5) {
      const len = this.buf.readUInt32BE(1);
      if (len > this.max) throw new Error(`a frame of ${len} bytes`);
      if (this.buf.length < 5 + len) break;
      out.push({ type: this.buf[0], payload: Buffer.from(this.buf.subarray(5, 5 + len)) });
      this.buf = this.buf.subarray(5 + len);
    }
    return out;
  }
}

/** The request's query: `{ app, mic, hear }`, or a 400 VoiceLineError. */
export function voiceLineParams(url) {
  const q = url.searchParams;
  const app = q.get("app");
  if (app !== null && (!app.trim() || app.length > 256 || /[\u0000-\u001f"]/.test(app))) throw new VoiceLineError(400, "app: a program's name (1…256 characters)");
  const pidRaw = q.get("pid");
  const pid = pidRaw === null ? null : Number(pidRaw);
  if (pid !== null && (!/^[1-9][0-9]{0,9}$/.test(pidRaw) || pid > 0xffffffff)) throw new VoiceLineError(400, "pid: a process id");
  if (pid !== null && app !== null) throw new VoiceLineError(400, "app= or pid=, not both");
  const micRaw = q.get("mic");
  if (micRaw !== null && !["0", "1", "true", "false"].includes(micRaw)) throw new VoiceLineError(400, "mic: 1 or 0");
  const mic = micRaw === "1" || micRaw === "true";
  const hearRaw = q.get("hear");
  const hear = hearRaw === null || hearRaw === "" ? 16_000 : Number(hearRaw);
  if (!Number.isInteger(hear) || hear < VOICE.rateMin || hear > VOICE.rateMax || hear % 50) throw new VoiceLineError(400, "hear: a rate of 8000…48000 Hz that makes whole 20 ms frames");
  return { app: app?.trim() ?? null, pid, mic, hear };
}

/** s16le mono at `rate` → Int16Array at 48 kHz (linear; `state` carries the position and the last sample across chunks). */
export function resampleTo48k(pcm, rate, state) {
  const n = pcm.length >> 1;
  if (!n) return new Int16Array(0);
  const at = (i) => pcm.readInt16LE(i * 2);
  if (rate === VOICE.mixRate) {
    const out = new Int16Array(n);
    for (let i = 0; i < n; i++) out[i] = at(i);
    state.last = out[n - 1];
    state.pos = 0;
    return out;
  }
  const step = rate / VOICE.mixRate;
  const out = [];
  let p = state.pos ?? 0;
  // positions in input samples; −1…0 is between the last chunk's last sample and this one's first
  while (p < n - 1 - 1e-9) {
    const i = Math.floor(p);
    const a = i < 0 ? (state.last ?? 0) : at(i);
    const b = at(i + 1);
    out.push(Math.round(a + (b - a) * (p - i)));
    p += step;
  }
  state.pos = Math.max(-1, p - n);
  state.last = at(n - 1);
  return Int16Array.from(out);
}

/** 48 kHz samples waiting, in chunks: `push`, `take` (added into a Float32Array), `clear`; counts what went through. */
class SampleQueue {
  constructor(max) {
    this.max = max;
    this.chunks = [];
    this.offset = 0;
    this.length = 0;
    this.pushed = 0;
    this.taken = 0;
  }

  push(samples) {
    if (!samples.length) return;
    let s = samples;
    const room = this.max - this.length;
    if (room <= 0) return;
    if (s.length > room) s = s.subarray(0, room);
    this.chunks.push(s);
    this.length += s.length;
    this.pushed += s.length;
  }

  /** Up to `n` samples added into `out` (as −1…1); how many. */
  take(out, n) {
    let k = 0;
    while (k < n && this.chunks.length) {
      const c = this.chunks[0];
      const m = Math.min(n - k, c.length - this.offset);
      for (let i = 0; i < m; i++) out[k + i] += c[this.offset + i] / 32768;
      k += m;
      this.offset += m;
      if (this.offset === c.length) {
        this.chunks.shift();
        this.offset = 0;
      }
    }
    this.length -= k;
    this.taken += k;
    return k;
  }

  clear() {
    this.taken += this.length;
    this.chunks = [];
    this.offset = 0;
    this.length = 0;
  }
}

/**
 * The watchers' copy of every line (`/audio`): each line's voice (type 2) and its watchers-only sound (type 3), at the
 * line's rate, resampled to 48 kHz, mixed, and handed to `sink(s16le mono 48 kHz)` in real time (a little ahead) —
 * the audio helper adds it to what it encodes; `sink` returns false (dropped) when no `/audio` capture runs. A line
 * without a microphone (no cable to time its marks) has them answered here, as its voice goes out.
 */
export class VoiceMixer {
  constructor({ sink, now = () => performance.now(), tickMs = VOICE.tickMs, leadMs = VOICE.leadMs } = {}) {
    this.sink = sink;
    this.now = now;
    this.tickMs = tickMs;
    this.lead = Math.round((leadMs * VOICE.mixRate) / 1000);
    this.sources = new Set();
    this.timer = null;
    this.active = false;
    this.t0 = 0;
    this.sent = 0;
  }

  /** A line's source: `rate(hz)`, `voice(pcm)`, `watchers(pcm)`, `mark(id)`, `clear()`; `onMarked(id)` when timed here. */
  add({ onMarked = null } = {}) {
    const max = VOICE.maxQueueSeconds * VOICE.mixRate;
    const src = {
      hz: VOICE.defaultHz,
      queues: { voice: new SampleQueue(max), watchers: new SampleQueue(max) },
      states: { voice: {}, watchers: {} },
      carry: { voice: null, watchers: null },
      marks: [],
      onMarked,
      rate: (hz) => {
        src.hz = hz;
        src.states = { voice: {}, watchers: {} };
        src.carry = { voice: null, watchers: null };
      },
      push: (kind, pcm) => {
        let b = src.carry[kind] ? Buffer.concat([src.carry[kind], pcm]) : pcm;
        src.carry[kind] = b.length & 1 ? Buffer.from(b.subarray(b.length - 1)) : null;
        if (b.length & 1) b = b.subarray(0, b.length - 1);
        src.queues[kind].push(resampleTo48k(b, src.hz, src.states[kind]));
        this.wake();
      },
      voice: (pcm) => src.push("voice", pcm),
      watchers: (pcm) => src.push("watchers", pcm),
      mark: (id) => {
        src.marks.push({ at: src.queues.voice.pushed, id });
        this.wake();
      },
      clear: () => {
        src.queues.voice.clear();
        src.states.voice = {};
        src.carry.voice = null;
        // what is before them will never go out: answered now
        for (const m of src.marks.splice(0)) src.onMarked?.(m.id);
      },
    };
    this.sources.add(src);
    return src;
  }

  remove(src) {
    this.sources.delete(src);
    if (!this.sources.size) this.stopTimer();
  }

  wake() {
    if (this.timer) return;
    this.timer = setInterval(() => this.tick(), this.tickMs);
    this.timer.unref?.();
    // the first tick once the frames that came with this one are in
    setImmediate(() => this.timer && this.tick());
  }

  stopTimer() {
    clearInterval(this.timer);
    this.timer = null;
    this.active = false;
  }

  /** What is due now goes out; marks whose voice went are answered. */
  tick() {
    const queued = [...this.sources].some((s) => s.queues.voice.length || s.queues.watchers.length);
    if (!this.active && queued) {
      // from silence: the clock starts again, `lead` ahead
      this.active = true;
      this.t0 = this.now();
      this.sent = 0;
    }
    if (this.active) {
      const due = Math.floor(((this.now() - this.t0) * VOICE.mixRate) / 1000) + this.lead;
      const n = Math.min(due - this.sent, VOICE.mixRate);
      if (n > 0) {
        const out = new Float32Array(n);
        let any = 0;
        for (const s of this.sources) any += s.queues.voice.take(out, n) + s.queues.watchers.take(out, n);
        this.sent += n;
        if (any) this.emit(out);
        else this.active = false;
      }
    }
    for (const s of this.sources) this.answerMarks(s);
    if (!this.active && ![...this.sources].some((s) => s.marks.length)) this.stopTimer();
  }

  answerMarks(s) {
    while (s.marks.length && s.marks[0].at <= s.queues.voice.taken) {
      const m = s.marks.shift();
      s.onMarked?.(m.id);
    }
  }

  emit(out) {
    // in records of at most 32768 samples (the helper's 64 KiB)
    for (let i = 0; i < out.length; i += 32_768) {
      const part = out.subarray(i, Math.min(out.length, i + 32_768));
      const b = Buffer.alloc(part.length * 2);
      for (let k = 0; k < part.length; k++) b.writeInt16LE(Math.max(-32768, Math.min(32767, Math.round(part[k] * 32768))), k * 2);
      this.sink?.(b);
    }
  }

  close() {
    this.stopTimer();
    this.sources.clear();
  }
}

/**
 * The lines of this server: `open(params)` → a `VoiceLine` (its helper said `ready`) or a VoiceLineError. One line at a
 * time may take the microphone (409 while another one's helper is alive); lines without one may be several.
 */
export class VoiceLines {
  constructor({ platform, path, stateFile, env = process.env, log = () => {}, spawnFn = spawn, mixer, openTimeoutMs = VOICE.openTimeoutMs }) {
    /** Linux: a line that died leaves PulseAudio modules, not only a default device: the helper looks for them itself. */
    this.modules = platform.id === "linux";
    this.path = path;
    this.stateFile = stateFile;
    this.env = env;
    this.log = log;
    this.spawn = spawnFn;
    this.mixer = mixer;
    this.openTimeoutMs = openTimeoutMs;
    this.lines = new Set();
    /** The helper that holds the microphone (until it exited: it puts the default recording device back first). */
    this.micHelper = null;
    /** A `--restore` running (Linux: a line waits for it, it would take the new one's default source for the dead one's). */
    this.restoring = null;
  }

  /**
   * `/status.features` `voiceLine` (an app can be heard: process loopback; PulseAudio) and `voiceMic` (a virtual cable to
   * speak into, or PulseAudio makes one: `mic=1` works), from the helper's `--probe`; kept 60 s when it answered, 10 s
   * when not.
   */
  async features() {
    const p = this.probed;
    if (p && Date.now() - p.at < (p.ok ? 60_000 : 10_000)) return p.features;
    this.probing ??= new Promise((resolve) => {
      let out = "";
      let child;
      const finish = (features, ok) => {
        clearTimeout(t);
        this.probed = { at: Date.now(), ok, features };
        this.probing = null;
        resolve(features);
      };
      const none = { voiceLine: false, voiceMic: false };
      const t = setTimeout(() => {
        child?.kill();
        finish(none, false);
      }, 3000);
      try {
        // Linux: whether PulseAudio loads modules is tried once per PulseAudio (`server`: which one said yes)
        child = this.spawn(this.path, ["--probe", ...(this.probedServer ? ["--server", this.probedServer] : [])], { stdio: ["ignore", "pipe", "ignore"], env: this.env });
      } catch {
        return finish(none, false);
      }
      child.stdout.setEncoding("utf8");
      child.stdout.on("data", (d) => (out += d));
      child.on("error", () => finish(none, false));
      // close: all it said is in (at its exit it may not be)
      child.on("close", () => {
        try {
          const j = JSON.parse(out.trim().split("\n")[0]);
          this.probedServer = j.cable === true && j.server ? j.server : null;
          finish({ voiceLine: j.loopback === true, voiceMic: j.cable === true }, true);
        } catch {
          finish(none, false);
        }
      });
    });
    return this.probing;
  }

  /**
   * A line that died without cleaning up: done now (at start; Linux: also after a helper that died). The default
   * recording device goes back; Linux: the modules it made go too (looked for whether or not the state file is there).
   */
  restore() {
    if (this.micHelper || this.restoring || !this.stateFile || (!this.modules && !existsSync(this.stateFile))) return;
    if (!this.modules) this.log("voice line: the default recording device was left on the cable; putting it back");
    try {
      const p = this.spawn(this.path, ["--restore", "--state", this.stateFile], { stdio: ["ignore", "ignore", "pipe"], env: this.env });
      if (this.modules) {
        this.restoring = new Promise((resolve) => {
          const done = () => {
            clearTimeout(t);
            this.restoring = null;
            resolve();
          };
          const t = setTimeout(() => (p.kill("SIGKILL"), done()), 8000);
          t.unref?.();
          p.on("exit", done);
          p.on("error", done);
        });
      }
      p.on("error", (e) => this.log(`voice line: --restore: ${e.message}`));
      p.stderr?.on("data", (d) => this.modules && this.log(`voice line helper: ${String(d).trim()}`));
    } catch (e) {
      this.log(`voice line: --restore: ${e.message}`);
    }
  }

  async open({ app, pid = null, mic, hear }) {
    if (mic && this.restoring) await this.restoring;
    if (mic && this.micHelper) throw new VoiceLineError(409, "another voice line has the microphone");
    if (!app && !pid && !mic) return new VoiceLine({ lines: this, params: { app, pid, mic, hear }, helper: null, ready: { t: "ready", app: null, mic: null } });
    const args = [...(app ? ["--app", app] : pid ? ["--pid", String(pid)] : []), ...(app || pid ? ["--hear", String(hear)] : []), ...(mic ? ["--mic", ...(this.stateFile ? ["--state", this.stateFile] : [])] : [])];
    let child;
    try {
      child = this.spawn(this.path, args, { stdio: ["pipe", "pipe", "pipe"], env: this.env });
    } catch (e) {
      throw new VoiceLineError(503, `the voice line helper cannot start: ${e.message}`);
    }
    if (mic) {
      this.micHelper = child;
      child.on("exit", (_code, signal) => {
        if (this.micHelper === child) this.micHelper = null;
        // killed: what it made is still there
        if (this.modules && signal && !this.closed) this.restore();
      });
      // it never started
      child.on("error", () => {
        if (this.micHelper === child && child.pid === undefined) this.micHelper = null;
      });
    }
    child.stdin.on("error", () => {});
    let lastErr = "";
    let partial = "";
    child.stderr.setEncoding("utf8");
    // whole lines only (its stderr is unbuffered: a line may come in pieces)
    child.stderr.on("data", (s) => {
      const lines = (partial + s).split("\n");
      partial = lines.pop();
      for (const l of lines) {
        if (!l.trim()) continue;
        lastErr = l.trim();
        this.log(`voice line helper: ${lastErr}`);
      }
    });
    child.stderr.on("end", () => partial.trim() && this.log(`voice line helper: ${(lastErr = partial.trim())}`));
    const reader = new FrameReader();
    const first = await new Promise((resolve, reject) => {
      const done = () => {
        clearTimeout(timer);
        child.stdout.off("data", onData);
        child.off("error", onError);
        child.off("close", onExit);
      };
      const fail = (status, why) => {
        done();
        try {
          child.stdin.end();
        } catch {}
        child.kill();
        reject(new VoiceLineError(status, why));
      };
      const onError = (e) => fail(503, `the voice line helper cannot start: ${e.message}`);
      const onExit = (code, signal) => fail(503, lastErr || `the voice line helper exited (${signal ?? `code ${code}`})`);
      const onData = (d) => {
        let frames;
        try {
          frames = reader.feed(d);
        } catch (e) {
          return fail(503, `voice line helper: ${e.message}`);
        }
        if (!frames.length) return;
        let msg = null;
        try {
          msg = frames[0].type === FRAME.json ? JSON.parse(frames[0].payload.toString()) : null;
        } catch {}
        if (msg?.t !== "ready") return fail(msg?.t === "error" && [400, 404, 409, 503].includes(msg.status) ? msg.status : 503, msg?.error ?? "the voice line helper said something else first");
        done();
        // held until the line is attached (a flowing stream without a listener loses its data)
        child.stdout.pause();
        resolve({ msg, rest: frames.slice(1) });
      };
      const timer = setTimeout(() => fail(503, `the voice line helper did not answer in ${this.openTimeoutMs / 1000} s`), this.openTimeoutMs);
      child.on("error", onError);
      // close, not exit: what it said last (an `error` and its status) comes first
      child.on("close", onExit);
      child.stdout.on("data", onData);
    });
    const line = new VoiceLine({ lines: this, params: { app, pid, mic, hear }, helper: child, reader, ready: first.msg, early: first.rest });
    return line;
  }

  close() {
    this.closed = true;
    for (const l of this.lines) l.close();
  }
}

/** One open line: `attach(socket, head)` after the 101, `close()`. */
export class VoiceLine {
  constructor({ lines, params, helper, reader = null, ready, early = [] }) {
    this.lines = lines;
    this.params = params;
    this.helper = helper;
    this.reader = reader;
    this.ready = ready;
    this.early = early;
    this.socket = null;
    this.closed = false;
    this.mic = params.mic;
    /** A mic line's marks go to the helper as numbers of their own; the client's ids (numbers or strings) come back. */
    this.markIds = new Map();
    this.markSeq = 0;
    // the watchers' copy; without a microphone the marks are timed by it
    this.source = lines.mixer.add({ onMarked: this.mic ? null : (id) => this.send(jsonFrame({ t: "marked", id })) });
    lines.lines.add(this);
    if (helper) {
      const ended = (code, signal) => {
        if (!this.closed) lines.log(`voice line: the helper ended (${signal ?? `code ${code}`})`);
        this.close();
      };
      // what it said last is passed on (`close`: its stdout is read), however slowly the client reads
      helper.on("close", ended);
      helper.on("exit", (code, signal) => setTimeout(ended, 1000, code, signal).unref?.());
    }
  }

  send(buf) {
    if (!this.socket || this.socket.destroyed) return true;
    return this.socket.write(buf);
  }

  attach(socket, head) {
    this.socket = socket;
    socket.setNoDelay?.(true);
    const { app, pid, mic, hear } = this.params;
    const what = app ?? (pid ? `pid ${pid}` : null);
    this.lines.log(`voice line: open${what ? ` on ${what} (hearing at ${hear} Hz)` : ""}${mic ? ", speaking into the microphone" : ""}`);
    this.send(jsonFrame(this.ready));
    // up: what the helper says, as it says it
    if (this.helper) {
      let held = false;
      const up = (frames) => {
        for (const f of frames) {
          if (f.type !== FRAME.json && f.type !== FRAME.pcm) continue;
          let out = frame(f.type, f.payload);
          if (f.type === FRAME.json) {
            let msg = null;
            try {
              msg = JSON.parse(f.payload.toString());
            } catch {}
            if (msg?.t === "marked") {
              if (!this.markIds.has(msg.id)) continue;
              out = jsonFrame({ t: "marked", id: this.markIds.get(msg.id) });
              this.markIds.delete(msg.id);
            }
          }
          if (!this.send(out) && !held) {
            // a client that reads slowly: the helper waits (its PCM is real time, so this is rare)
            held = true;
            this.helper.stdout.pause();
            socket.once("drain", () => {
              held = false;
              this.helper?.stdout.resume();
            });
          }
        }
      };
      up(this.early);
      this.helper.stdout.on("data", (d) => {
        try {
          up(this.reader.feed(d));
        } catch (e) {
          this.lines.log(`voice line: ${e.message}`);
          this.close();
        }
      });
      this.helper.stdout.resume();
    }
    // down: the client's frames
    const reader = new FrameReader();
    const down = (d) => {
      let frames;
      try {
        frames = reader.feed(d);
      } catch (e) {
        this.send(jsonFrame({ t: "error", error: e.message }));
        return this.close();
      }
      for (const f of frames) this.fromClient(f);
    };
    if (head?.length) down(head);
    socket.on("data", down);
    socket.on("error", () => {});
    socket.on("close", () => this.close());
    socket.on("end", () => this.close());
    socket.resume();
  }

  toHelper(buf) {
    if (this.mic && this.helper && !this.helper.stdin.destroyed) this.helper.stdin.write(buf);
  }

  fromClient({ type, payload }) {
    if (type === FRAME.pcm) {
      this.toHelper(frame(FRAME.pcm, payload));
      this.source.voice(payload);
    } else if (type === FRAME.watchers) {
      this.source.watchers(payload);
    } else if (type === FRAME.json) {
      let msg;
      try {
        msg = JSON.parse(payload.toString());
      } catch {
        return this.send(jsonFrame({ t: "error", error: "a JSON frame that does not parse" }));
      }
      if (msg?.t === "rate") {
        if (!Number.isInteger(msg.hz) || msg.hz < VOICE.rateMin || msg.hz > VOICE.rateMax) return this.send(jsonFrame({ t: "error", error: "rate: hz is 8000…48000" }));
        this.toHelper(jsonFrame({ t: "rate", hz: msg.hz }));
        this.source.rate(msg.hz);
      } else if (msg?.t === "mark") {
        if (!(typeof msg.id === "string" || (typeof msg.id === "number" && Number.isFinite(msg.id)))) return this.send(jsonFrame({ t: "error", error: "mark: id is a number or a string" }));
        if (this.mic) {
          const seq = ++this.markSeq;
          this.markIds.set(seq, msg.id);
          this.toHelper(jsonFrame({ t: "mark", id: seq }));
        } else this.source.mark(msg.id);
      } else if (msg?.t === "clear") {
        this.toHelper(jsonFrame({ t: "clear" }));
        this.source.clear();
      }
      // another `t`: skipped (a newer client)
    }
    // other types: ignored (an open set)
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    this.lines.lines.delete(this);
    this.lines.mixer.remove(this.source);
    const h = this.helper;
    if (h) {
      // the end of its stdin ends it (the microphone goes back first); a helper that hangs is killed
      try {
        h.stdin.end();
      } catch {}
      if (h.exitCode === null && h.signalCode == null) {
        const t = setTimeout(() => h.kill(), 3000);
        t.unref?.();
        h.once("exit", () => clearTimeout(t));
      }
    }
    if (this.socket && !this.socket.destroyed) this.socket.end();
    this.lines.log("voice line: closed");
  }
}
