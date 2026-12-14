import { type ControlDevice, type ControlRole, type Display, type Input, type Modifier, type Phase } from "@yoyocontrol/screen-web";
import { ClipboardActions, ClipboardState } from "./clipboard-model.js";
import type { ClipboardPut, ClipboardPutResponse, ClipboardStatus, ScreenBackend, ScreenStatus } from "./contracts.js";
import { type DragStep, type Point, type ScrollStep } from "./gestures.js";
import { ScreenPicture } from "./picture.js";
/**
 * One computer's screen without any UI (the web `YoyoScreenSession`, as the iOS kit's): everything a host needs to
 * show it and drive it with views of its own — the library draws nothing but the picture and its pointer
 * (`picture`, a `ScreenPicture` the host mounts in a box of its own).
 *
 * - **State**: the status (`status`, `statusError`, `platform`), the connection (`phase()`, `hasPicture`, `locked`),
 *   who controls (`role`, `controllerSince`, `controlling`, `canTake`, `taking`), the sound (`hasAudio`, `audioOn`,
 *   `audioHeard`, `audioVolume`), the displays (`displays`, `display`), the clipboard (`clipboard`, `clipboardOn`), the
 *   sticky modifiers (`modifiers`). `subscribe(fn)` says what changed (`ScreenChange`); `onNotice(fn)` says what
 *   happened that a host may want to tell the user (`ScreenNotice`: another device took over, the screen is no longer
 *   this device's, an input was dropped and the take button should be pointed at…). Words are the host's.
 * - **Commands**: `takeControl()`, `releaseControl()`, `setAudioOn`, `setAudioVolume`, `selectDisplay`,
 *   `retryConnection`, `requestPermissions`, input (`click`, `move`, `scroll`, `scrollBy`, `drag`, `mouseClick`,
 *   `rightClick`, `key`, `keyInput`, `type`, `shortcut`, `paste`, `send`), the clipboard (`putClipboard`,
 *   `copyFromComputer`).
 * - **When it takes the screen** (`controlPolicy`): `"input"` (default) — a real input (`requestInput`) takes it, the
 *   user winning over an agent, another device's control only with the take button; `"explicit"` — only
 *   `takeControl()` takes it, an input without control is dropped and `nudge` noticed.
 *
 * `start()` begins (the status, the computer's events, the stream once the status allows it); it follows the page
 * (hidden or left: the stream stops and control this session took goes back; shown again: on again) unless
 * `followsPage: false`. `stop()` ends it for good.
 */
export interface ScreenSessionOptions {
    /** The prefix of every localStorage key it reads or writes (`<ns>Audio`, `<ns>AudioVolume`, `<ns>DeviceId`). Default "Yoyo". */
    preferencesNamespace?: string;
    /** This device's id as the computer knows it (≤ 128 characters). Default: a random id kept in `<ns>DeviceId`. */
    deviceId?: string | null;
    /** This device's name for the other devices (default: "Chrome on Mac", "Safari on iPhone"). */
    deviceName?: string | null;
    /** When the screen is taken (see the class). Default "input". */
    controlPolicy?: "input" | "explicit";
    /** This device's display stays on while the session runs (the Screen Wake Lock API). Default true. */
    keepAwake?: boolean;
    /** After a click, whether to look if it focused a text field (`editableFocused`). Default true. */
    autoKeyboard?: boolean;
    /** Hidden / left page: stop (control given back); shown again: on again. Default true. */
    followsPage?: boolean;
    /** Every error of its requests goes here first; true = handled (no `failed` notice). */
    handleError?(error: unknown): boolean;
}
/** What changed (several may come at once, one call each). */
export type ScreenChange = 
/** The status (what the computer is and can do; `canShow`, `canControl`, `platform`). */
"status"
/** Who controls, `controlling`, `canTake`, `taking`. */
 | "control"
/** The connection's phase, `hasPicture`, `locked`. */
 | "connection"
/** The sound: `hasAudio`, `audioOn`, `audioPlaying` (not `audioHeard`, which follows the sound itself: look at it
 *  while you show it, a few times a second). */
 | "audio"
/** The displays or the one shown. */
 | "display"
/** The clipboard: `clipboardOn`, `clipboard`'s state. */
 | "clipboard"
/** The sticky modifiers. */
 | "modifiers"
/** `active` (the page shown, the session running). */
 | "active";
/** What happened that a host may tell the user. */
export type ScreenNotice = 
/** This device took the screen (`byInput`: a real input took it, not the take button). */
{
    t: "took";
    byInput: boolean;
}
/** Another device took the screen from this one (its name, null when it gave none). */
 | {
    t: "tookOver";
    name: string | null;
}
/** The screen is no longer this device's (an input was refused). */
 | {
    t: "noLongerControl";
}
/** Someone else is using the computer (at it, or through `app`): input waits; control stays. Once per stretch. */
 | {
    t: "elsewhere";
    app: string | null;
    atComputer: boolean;
}
/** An input without control was dropped: point at the take button. */
 | {
    t: "nudge";
}
/** The computer's pairing window opened (it never shows in a remote picture). */
 | {
    t: "pairingOpen";
}
/** A click focused a text field on the computer: a soft keyboard may come up. */
 | {
    t: "editableFocused";
}
/** The permission prompts are up on the computer. */
 | {
    t: "permissionPrompted";
}
/** A request failed (and `handleError` didn't take it). */
 | {
    t: "failed";
    error: unknown;
    during: "control" | "input" | "permissions";
};
export declare class YoyoScreenSession {
    readonly backend: ScreenBackend;
    /** The picture and its pointer: mount it in a box of the host's (`picture.mount(box)`). */
    readonly picture: ScreenPicture;
    private opts;
    private media;
    private queue;
    private readonly clicks;
    private clickTimer;
    private _status;
    private _statusError;
    private _displayId;
    private heldByMe;
    private _taking;
    private afterTake;
    private takeWhenKnown;
    private takeByInput;
    private _viewOnly;
    private _quiet;
    private viewers;
    /** What "control" last said (it is said again only when one of these changed). */
    private controlSaid;
    private readonly _modifiers;
    private activeFlag;
    private statusTimer;
    private events;
    private focusLook;
    private focusUnsupported;
    private readonly wake;
    private readonly off;
    private dragHeld;
    private _clipboard;
    private unobserveClipboard;
    private _clipboardOn;
    private readonly listeners;
    private readonly noticeListeners;
    /** Whether a click looks at the focus now (a host's: a soft keyboard could come up — touch, not already up). */
    shouldLookAtFocus: () => boolean;
    constructor(backend: ScreenBackend, options?: ScreenSessionOptions);
    /** Changes the options (the control policy, names, the error handler…) while it runs. */
    setOptions(o: ScreenSessionOptions): void;
    /** Called with what changed (synchronously, as it changes). Returns the unsubscribe. */
    subscribe(fn: (c: ScreenChange) => void): () => void;
    onNotice(fn: (n: ScreenNotice) => void): () => void;
    private emit;
    private notice;
    get started(): boolean;
    /** Running and shown (the page visible): the stream may play, the status is polled. */
    get active(): boolean;
    start(): void;
    /** Ends it for good: the stream, the sound, the events; control this session took goes back. */
    stop(): void;
    /** Back on after `pause()` (a host that follows the page itself: `followsPage: false`). */
    resume(): void;
    /** Stops the stream and the polling for now; `release`: control this session took goes back. */
    pause(release?: boolean): void;
    private activate;
    private deactivate;
    private listen;
    private get ns();
    private pref;
    private setPref;
    /** This device as the computer knows it. */
    get device(): ControlDevice;
    private get deviceId();
    get status(): ScreenStatus | null;
    /** Why there is no status (the computer couldn't be reached), while there is none. */
    get statusError(): unknown;
    /** "mac", "linux", "windows"… (what an earlier answer said, the backend's hint, else "mac"). */
    get platform(): string;
    get isMac(): boolean;
    /** The picture can show: the computer answered, it is available, Screen Recording is granted. */
    get canShow(): boolean;
    /** Input is possible at all: the picture shows and Accessibility is granted. */
    get canControl(): boolean;
    /** Asks the computer for its status now. */
    refreshStatus(): Promise<void>;
    private apply;
    /** Shows the permission prompts on the computer (`permissionPrompted`, then a fresh status). */
    requestPermissions(): Promise<void>;
    private followEvents;
    private stopEvents;
    private event;
    /** The connection's phase now (live, reconnecting with why, unavailable with when to retry…). */
    phase(): Phase;
    /** A picture has been drawn (the last one stays while the stream comes back). */
    get hasPicture(): boolean;
    /** The computer's screen is locked (its console). */
    get locked(): boolean;
    /** Retry (the display was unavailable): ask again now, keeping the still. */
    retryConnection(): void;
    /** The stats line (not localized: codec, fps, the way, the playout, the sound…). Each call starts a new window. */
    statsText(): string;
    get displays(): Display[];
    /** The display shown (the main one until another is selected). */
    get display(): Display | null;
    get displayId(): number | undefined;
    selectDisplay(id: number): void;
    /** The computer has sound this browser can play (a speaker has something to say). */
    get hasAudio(): boolean;
    /** On (remembered: `<ns>Audio`). */
    get audioOn(): boolean;
    /** "off" / "starting" / "waiting" / "playing" / "none". */
    get audioPlaying(): string;
    /** The computer is making a sound now (follows the sound itself: look at it a few times a second). */
    get audioHeard(): boolean;
    /** How loud it plays on this device, 0…1 (remembered: `<ns>AudioVolume`). */
    get audioVolume(): number;
    /** At a user gesture: the browser lets the sound start. */
    setAudioOn(on: boolean): void;
    setAudioVolume(v: number): void;
    /** No sound for now (the picture shown inside a host's page as a still-life): on again, it starts as it would when
     *  the session opens — by itself after a gesture on the page. */
    get quiet(): boolean;
    set quiet(on: boolean);
    /** A user gesture on the page: a sound that is on but couldn't start without one starts now. */
    gesture(): void;
    /** Who holds the screen as this device sees it: `me`, `agent`, `other` (with its name), `free`. */
    get role(): ControlRole;
    get controllerSince(): number | null;
    get explicit(): boolean;
    /** Input goes from here now. */
    get controlling(): boolean;
    /** A real input could take the screen now (not view only, not watching another device's control). */
    get canTake(): boolean;
    /** A take is on its way. */
    get taking(): boolean;
    /**
     * View only (a host's full screen on a phone, a phone turned to landscape, the picture inside the host's page):
     * nothing takes the screen, control this session took goes back, a held drag is let go.
     */
    get viewOnly(): boolean;
    set viewOnly(on: boolean);
    /**
     * The take button ("Take Control", "Take Over": another device's control too). Asked before the status came, it
     * takes the screen as soon as it does. Nothing when the screen is this device's already or can't be controlled.
     */
    takeControl(): Promise<void>;
    /** The give-back button: the screen goes back (also control this device held before this session) and it watches
     *  again — the same picture, nothing reopened. */
    releaseControl(): void;
    /**
     * A real input (a touch, a click, a scroll, a key, typed text, a paste into the computer): in control `then` runs
     * now; else the session takes the screen if it may (the input policy; over an agent too: the user wins) and `then`
     * runs once it controls. Watching another device's control, or under the explicit policy, it is dropped (`nudge`).
     */
    requestInput(then?: () => void): "go" | "take" | "nudge" | "ignore";
    /** While a take is on its way: `fn` runs once it controls (the click of the press that took it). false: no take. */
    afterTaken(fn: () => void): boolean;
    /** The first finger came down (`down`) on a surface of the picture, or the last one lifted. Not in control: the
     *  touch takes the screen (watching another device's control: only the take button does). `deferTake`: a touch that
     *  may be a pinch (zooming isn't input), taken later by what it turns out to be. */
    fingers(down: boolean, deferTake?: boolean): void;
    /** A press / release of a mouse button on the picture (interactive playback while it is down). */
    pressed(down: boolean): void;
    private setControl;
    /** Gives the screen back if this session took it (`leaving`: the page may be going away — keepalive). */
    private releaseHeld;
    /** Not in control: what was on its way stops (interactive playback, queued input, sticky modifiers). */
    private settle;
    /** One input as it is (the display shown added to a pointer's). Goes only in control. */
    send(i: Input): void;
    /** The sticky modifiers (a key bar's ⌘ ⇧ ⌥ ⌃): the next click or key carries them, then they go. */
    get modifiers(): ReadonlySet<Modifier>;
    toggleModifier(m: Modifier): void;
    /** The armed modifiers, disarmed, merged with `withMods` (in ⌘ ⇧ ⌥ ⌃ order). */
    takeModifiers(withMods?: Modifier[]): Modifier[];
    /** `m` with the armed modifiers (still armed). */
    withSticky(m: Modifier[]): Modifier[];
    /** A click (a trackpad's tap, a finger's on the picture) at `p`, in control. */
    click(kind: "click" | "doubleClick" | "rightClick", p: Point): void;
    /** A mouse's click with its `detail` (a double click goes as one `doubleClick`: screen-web's ClickGate). */
    mouseClick(p: Point, detail: number, withMods: Modifier[]): void;
    /** A mouse's right click at `p`. */
    rightClick(p: Point, withMods?: Modifier[]): void;
    /** A click waiting for its double goes now (before another input). */
    flushClicks(): void;
    /** The pointer to `p` (`button`: held, a drag). */
    move(p: Point, button?: "left"): void;
    /** A trackpad's scroll step (its delta and velocity in fractions of the display) at `p`. */
    scroll(step: ScrollStep, p: Point): void;
    /** A scroll in the display's points at `p` (a wheel, a finger), with its phase and velocity when it has them. */
    scrollBy(dx: number, dy: number, p: Point, phase?: ScrollStep["phase"], vx?: number, vy?: number, movePointer?: boolean): void;
    /** An input that isn't a held touch went (a wheel's step): playback stays interactive for a moment. */
    pulse(): void;
    /** A live drag's step: `down` / `up` in order with everything else, the held moves merged. */
    drag(step: DragStep): void;
    /** The session stops mid-drag: `up` goes now, past the queue (best effort). */
    private liftDrag;
    /** A named key (`escape`, `tab`, `left`…; docs/PROTOCOL.md) with the sticky modifiers — a real input (takes the
     *  screen under the input policy). */
    key(name: string): void;
    /** A key from the keyboard (screen-web's `keyInput`), in control, with the sticky modifiers. */
    keyInput(k: Input): void;
    /** Text, as typed, in control. */
    type(text: string): void;
    /** A plain character with a sticky modifier armed: the shortcut (⌘C), in control. */
    shortcut(ch: string): void;
    /** The platform's paste key (⌘V, Ctrl+V; Shift+Insert on Linux), in control. */
    paste(): void;
    /** When input last waited for someone else (ms, `performance.now()`): its notice comes again after a quiet spell. */
    private lastElsewhere;
    private inputFailed;
    private handleError;
    /** After a click: whether the focused element takes typing (`editableFocused`), looked at a few times. */
    private lookAtFocus;
    /** Stops looking at the focus (a finger came down, the keyboard came up). */
    dropFocusLook(): void;
    /** The computer's clipboard (its summary, loaded on demand; null: none — `features.clipboard`, else the Mac's). */
    get clipboard(): ClipboardState | null;
    /** The clipboard works here (the computer has one, the backend reaches it, it answered). */
    get clipboardOn(): boolean;
    private updateClipboardCapability;
    /**
     * Something onto the computer's clipboard (`putClipboard`); `paste`: text goes in with the paste key right after —
     * a real input (watching, it takes the screen first; `pasted` when the key went). Resolves to what happened:
     * `pasting` (the key goes, or will once the screen is this device's), `copied` (on the computer's clipboard only: the
     * screen can't be taken from here), `sent` (files: where they were saved). Throws what the backend threw.
     */
    putClipboard(put: ClipboardPut, paste?: boolean, pasted?: () => void): Promise<{
        t: "pasting" | "copied" | "sent";
        response: ClipboardPutResponse;
    }>;
    /** The computer's clipboard now (loaded fresh) and what copying it here means (`ClipboardActions.copyMove`). */
    copyFromComputer(): Promise<{
        status: ClipboardStatus;
        move: ReturnType<typeof ClipboardActions.copyMove>;
    }>;
}
/** This browser's clipboard: an image as a file (when `files`), else its text. Throws when the browser refuses. */
export declare function readBrowserClipboard(files: boolean): Promise<{
    text?: string | null;
    files?: File[];
}>;
