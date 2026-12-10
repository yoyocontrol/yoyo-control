import type { AVSyncAudio } from "./avsync.js";
import type { ScreenLink } from "./link.js";
import type { AudioStats } from "./stats.js";
import type { ScreenTransport } from "./transport.js";
import type { AudioReport } from "./types.js";
/**
 * The computer's sound on a screen page (docs/PROTOCOL.md「声音」): Opus packets (20 ms, 48 kHz stereo) — `POST /audio`
 * through the page's transport in the stream's multipart framing, or `audio.open` on a link (`ScreenAudioOptions.link`)
 * — → WebCodecs' AudioDecoder → a timed jitter buffer in an AudioWorklet (`AudioJitter` + `AudioScheduler`): each packet
 * is heard at its slot (its `X-Audio-Time` + the measured base delay + the depth), a gap in its seq is concealed with
 * silence, the depth follows the path's jitter and the A/V sync (`AVSyncDriver`). A browser without AudioDecoder or
 * AudioWorklet has no speaker. 404 / 403 / 501 = no sound here (not asked again this visit), 503 = can't capture now
 * (asked again in 30 s), any other end reopens (AudioPolicy).
 */
export declare const hasAudioDecoder: () => boolean;
/** What the speaker shows. */
export type AudioState = "off" | "starting" | "playing" | "waiting" | "none";
/** The buffer's start depth on a remote path (ms; the LAN starts at `AUDIO_LAN_FLOOR_MS`). */
export declare const TARGET_MS = 120;
/** Opus packets here are 20 ms (960 frames at 48 kHz); gaps up to this many packets are concealed by libopus. */
export declare const AUDIO_PACKET_FRAMES = 960;
export declare const AUDIO_PLC_MAX_PACKETS = 5;
/** The decoder counts as stuck with this many packets in it and nothing out for this long (ms). */
export declare const AUDIO_DECODER_STUCK_PACKETS = 5;
export declare const AUDIO_DECODER_STUCK_MS = 150;
/** `X-Audio-Video-Offset` when the server doesn't say (ms). */
export declare const DEFAULT_VIDEO_OFFSET_MS = 31;
/** The worklet: `AudioScheduler`'s own source, run on the audio thread (`__name`: what a bundler keeping names may
 *  have put into that source). The build also writes it out as `timed-ring.worklet.js` beside this module
 *  (scripts/worklet.mjs): `addWorklet` loads that file first. */
export declare const AUDIO_WORKLET_SOURCE: string;
/**
 * The gain a volume gives (`ScreenAudio.setVolume`): the volume is the slider's position, 0…1, and loudness is heard
 * by ratio, so the gain is its square — half way down the slider sounds about half as loud, not barely quieter.
 * Anything that is no number counts as full. Pure.
 */
export declare function volumeGain(volume: number): number;
export declare function opusDescription(cookie: string | null): Uint8Array | undefined;
/** `X-Audio-Video-Offset` (ms, may be negative); missing, garbled or beyond ±2 s: DEFAULT_VIDEO_OFFSET_MS. */
export declare function videoOffsetMs(value: string | null | undefined): number;
export interface ScreenAudioOptions {
    /** The way in use carries the media itself: the sound opens on it (`audio.open`) instead of `POST /audio`. Asked at
     *  each open (the way may change between two). */
    link?: () => ScreenLink | null;
    /** The path is the local network: the buffer's lower floor (asked at each open; default: a link's
     *  `isLocalNetwork`, else false). */
    lan?: () => boolean;
}
export declare class ScreenAudio implements AVSyncAudio {
    private readonly transport;
    private readonly onState;
    private readonly options;
    private ctx;
    private node;
    private decoder;
    private ctrl;
    private linkStream;
    private timer;
    private readonly policy;
    private on;
    /** The volume here, 0…1 (`setVolume`), and the node that applies it. */
    private level;
    private gain;
    /** Which `start()` is under way: one held at `resume()` and overtaken (stopped, started again) opens nothing. */
    private startRun;
    private gaveUp;
    private ts;
    private generation;
    private readonly pending;
    private decoderConfig;
    /** The wasm decoder once it is ready (packets go there instead of `decoder`). */
    private wasm;
    /** When the decoder last gave a packet out (its watchdog). */
    private outputAt;
    private jitter;
    private lan;
    private offset;
    private worklet;
    private lastUnderruns;
    private diag;
    /** The last packet's seq (the wasm decoder conceals the ones missing before the next). */
    private lastSeq;
    private soundAt;
    private bytes;
    private syncReport;
    private reported;
    private seq;
    /** `options` (additive): a link to open the sound on, the route's floor. */
    constructor(transport: ScreenTransport, onState: (s: AudioState) => void, options?: ScreenAudioOptions);
    get given(): boolean;
    /** How loud the computer's sound plays here, 0…1 (1: as it comes; `volumeGain`). It stays across stops and starts,
     *  and a change is eased over a few milliseconds (no click). The stream, its buffer and the A/V sync don't change. */
    get volume(): number;
    setVolume(volume: number): void;
    /** Sound was heard — a packet that is not silence — within `withinMs` of `now`: what a speaker shows as "playing
     *  now", as apart from the stream being open (a computer that plays nothing sends silence, or nothing). */
    heard(now?: number, withinMs?: number): boolean;
    /**
     * Turn the sound on. From a click it starts at once. Called without one (a page reached by a gesture, which most
     * browsers count: `navigator.userActivation.hasBeenActive`) it starts if the browser lets the AudioContext run, and
     * is otherwise held there, "starting", until `unlock()` at the next gesture.
     */
    start(): Promise<void>;
    /** A user gesture on the page: a sound still held at its start by the browser (no gesture then) goes now. */
    unlock(): void;
    /** Turn it off (the stream closes; the context is kept for the next start). */
    stop(): void;
    /** The page is gone. */
    dispose(): void;
    /** The stats line's numbers (`audioStatsLine`). */
    stats(now?: number): AudioStats;
    /** The playout report's `audio` (counts since the previous call); null while nothing plays. */
    report(now?: number): AudioReport | null;
    /** The sound's delays for `AVSync` (ms, this clock − the computer's, aligned to the pictures' times by the offset). */
    syncDelays(now?: number): {
        delay: number | null;
        ownDelay: number | null;
        soundRecent: boolean;
    } | null;
    setSyncDelayGoal(goalMs: number | null): void;
    setSyncReport(skewMs: number | null, floorMs: number | null): void;
    private giveUp;
    private closeStream;
    /** A new stream: the buffer's estimate starts over on another route (the same route keeps what it learned). */
    private begin;
    /** The wasm decoder for this stream: packets go to it from when it is ready (WebCodecs until then). */
    private startWasm;
    private decoderFailed;
    private open;
    private openLink;
    /** The stream ended by itself: the policy says whether and when to open again. */
    private ended;
    /** One Opus packet: its delay into the estimate, then the decoder (its slot is set when it comes out). */
    private packet;
    private play;
    /** `n` packets lost right before `next`: one decode without data (libopus' PLC gives up to 120 ms), cut into
     *  packets of the stream's size with their seqs and times. */
    private conceal;
    /** A decoded packet (planar; `r` null for mono) to the player, at its slot. */
    private deliver;
    private fromWorklet;
    private depthNow;
    /** The output's latency: what a sample takes from the worklet to the speaker (ms). */
    private outputLatencyMs;
    /** The context frame heard at page time `t` (ms). */
    private frameAt;
    /** The page time (ms) context frame `frame` is heard at. */
    private timeOf;
    /** Heard now − the macTime of the sample heard now (ms; null: not playing). */
    private playingDelay;
    private kbps;
}
