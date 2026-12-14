import {
  ClickGate,
  deviceName,
  InputQueue,
  mainDisplay,
  PASTE_KEY,
  type ControlDevice,
  type ControlRole,
  type Display,
  type Input,
  type Modifier,
  type Phase,
} from "@yoyocontrol/screen-web";
import { ClipboardActions, ClipboardState, clipboardSupported } from "./clipboard-model.js";
import type { ClipboardPut, ClipboardPutResponse, ClipboardStatus, ScreenBackend, ScreenEvent, ScreenStatus } from "./contracts.js";
import { TwoFingerScroll, type DragStep, type Point, type ScrollStep } from "./gestures.js";
import { ScreenPicture } from "./picture.js";
import { ScreenMedia } from "./session.js";
import { ControlModel, controlAnswer, controlledElsewhere, inputElsewhere } from "./viewer.js";
import { WakeKeeper } from "./wake.js";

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
  | "status"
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
  | { t: "took"; byInput: boolean }
  /** Another device took the screen from this one (its name, null when it gave none). */
  | { t: "tookOver"; name: string | null }
  /** The screen is no longer this device's (an input was refused). */
  | { t: "noLongerControl" }
  /** Someone else is using the computer (at it, or through `app`): input waits; control stays. Once per stretch. */
  | { t: "elsewhere"; app: string | null; atComputer: boolean }
  /** An input without control was dropped: point at the take button. */
  | { t: "nudge" }
  /** The computer's pairing window opened (it never shows in a remote picture). */
  | { t: "pairingOpen" }
  /** A click focused a text field on the computer: a soft keyboard may come up. */
  | { t: "editableFocused" }
  /** The permission prompts are up on the computer. */
  | { t: "permissionPrompted" }
  /** A request failed (and `handleError` didn't take it). */
  | { t: "failed"; error: unknown; during: "control" | "input" | "permissions" };

const STATUS_EVERY_MS = 10_000;
const FOCUS_LOOKS_MS = [250, 650, 1500];

/** What a computer last said it is (per `cacheScope`): an answer that doesn't say keeps it. */
const knownPlatform = new Map<string, string>();
const knownFeatures = new Map<string, NonNullable<ScreenStatus["features"]>>();

function noteCapabilities(s: ScreenStatus, scope: string): ScreenStatus {
  if (s.platform) knownPlatform.set(scope, s.platform);
  if (s.features) knownFeatures.set(scope, s.features);
  return { ...s, platform: knownPlatform.get(scope) ?? null, features: knownFeatures.get(scope) ?? null };
}

const ORDER: Modifier[] = ["cmd", "shift", "alt", "ctrl"];

export class YoyoScreenSession {
  /** The picture and its pointer: mount it in a box of the host's (`picture.mount(box)`). */
  readonly picture: ScreenPicture;
  private opts: ScreenSessionOptions;
  private media: ScreenMedia | null = null;
  private queue: InputQueue | null = null;
  private readonly clicks: ClickGate;
  private clickTimer: ReturnType<typeof setTimeout> | null = null;
  private _status: ScreenStatus | null = null;
  private _statusError: unknown = null;
  private _displayId: number | undefined;
  private heldByMe = false;
  private _taking: Promise<void> | null = null;
  private afterTake: (() => void)[] = [];
  private takeWhenKnown = false;
  private takeByInput = false;
  private _viewOnly = false;
  private _quiet = false;
  private viewers = new ControlModel();
  /** What "control" last said (it is said again only when one of these changed). */
  private controlSaid = "";
  private readonly _modifiers = new Set<Modifier>();
  private activeFlag = false;
  private statusTimer: ReturnType<typeof setInterval> | null = null;
  private events: AsyncIterator<ScreenEvent> | null = null;
  private focusLook: { cancelled: boolean } | null = null;
  private focusUnsupported = false;
  private readonly wake = new WakeKeeper();
  private readonly off: (() => void)[] = [];
  private dragHeld: { display: number | undefined; p: Point } | null = null;
  private _clipboard: ClipboardState | null = null;
  private unobserveClipboard: (() => void) | null = null;
  private _clipboardOn = false;
  private readonly listeners = new Set<(c: ScreenChange) => void>();
  private readonly noticeListeners = new Set<(n: ScreenNotice) => void>();
  /** Whether a click looks at the focus now (a host's: a soft keyboard could come up — touch, not already up). */
  shouldLookAtFocus: () => boolean = () => true;

  constructor(
    readonly backend: ScreenBackend,
    options: ScreenSessionOptions = {},
  ) {
    this.opts = { ...options };
    this.picture = new ScreenPicture({ display: () => this.display, canShow: () => this.canShow });
    this.clicks = new ClickGate((i) => this.send(i));
  }

  /** Changes the options (the control policy, names, the error handler…) while it runs. */
  setOptions(o: ScreenSessionOptions): void {
    const policy = this.opts.controlPolicy;
    this.opts = { ...o };
    if (this.media && o.keepAwake !== undefined && this.activeFlag) this.wake.set(o.keepAwake !== false);
    if (o.controlPolicy !== policy) this.emit("control");
  }

  /** Called with what changed (synchronously, as it changes). Returns the unsubscribe. */
  subscribe(fn: (c: ScreenChange) => void): () => void {
    this.listeners.add(fn);
    return () => this.listeners.delete(fn);
  }

  onNotice(fn: (n: ScreenNotice) => void): () => void {
    this.noticeListeners.add(fn);
    return () => this.noticeListeners.delete(fn);
  }

  private emit(c: ScreenChange): void {
    if (c === "control") {
      const r = this.viewers.role;
      const now = [r.t, r.t === "other" ? (r.name ?? "") : "", this.controlling, this.canTake, this.canControl, this.taking, this._viewOnly, this.explicit].join("|");
      if (now === this.controlSaid) return;
      this.controlSaid = now;
    }
    for (const fn of [...this.listeners]) fn(c);
  }

  private notice(n: ScreenNotice): void {
    for (const fn of [...this.noticeListeners]) fn(n);
  }

  // ---------------------------------------------------------------- lifecycle

  get started(): boolean {
    return this.media !== null;
  }
  /** Running and shown (the page visible): the stream may play, the status is polled. */
  get active(): boolean {
    return this.activeFlag;
  }

  start(): void {
    if (this.media) return;
    const ns = this.ns;
    const media = new ScreenMedia(
      this.backend,
      { canvas: this.picture.canvas, audioKey: ns + "Audio" },
      {
        picture: (w, h) => {
          this.picture.pictureArrived(w, h);
          this.emit("connection");
        },
        cursor: (c) => this.picture.cursorArrived(c),
        streamOpened: () => this.picture.streamOpened(),
        connection: () => this.emit("connection"),
        audio: () => this.emit("audio"),
        refreshStatus: () => void this.refreshStatus(),
        handleError: (e) => this.handleError(e),
      },
    );
    this.media = media;
    media.quiet = this._quiet;
    // over a link input goes at once into its media layer (merged per turn); over HTTP one request at a time
    this.queue = new InputQueue(
      (i) => media.deliver(i),
      (e) => this.inputFailed(e),
      Date.now(),
      undefined,
      { link: () => this.media?.linkInput((e) => this.inputFailed(e)) ?? null },
    );
    media.newVisit();
    this.focusUnsupported = false;
    if (this.opts.followsPage !== false) this.listen();
    this.updateClipboardCapability();
    if (typeof document === "undefined" || document.visibilityState !== "hidden") this.activate();
  }

  /** Ends it for good: the stream, the sound, the events; control this session took goes back. */
  stop(): void {
    const m = this.media;
    if (!m) return;
    this.deactivate(true);
    m.dispose();
    this.media = null;
    this.queue = null;
    this.unobserveClipboard?.();
    this.unobserveClipboard = null;
    this._clipboard = null;
    this._clipboardOn = false;
    for (const f of this.off.splice(0)) f();
    // a start after this one knows nothing yet (a take asked before its first status waits for it)
    this._status = null;
    this._statusError = null;
    this._displayId = undefined;
    this.heldByMe = false;
    this.takeWhenKnown = false;
    this.viewers = new ControlModel();
    this.controlSaid = "";
  }

  /** Back on after `pause()` (a host that follows the page itself: `followsPage: false`). */
  resume(): void {
    this.activate();
  }

  /** Stops the stream and the polling for now; `release`: control this session took goes back. */
  pause(release = true): void {
    this.deactivate(release);
  }

  private activate(): void {
    const m = this.media;
    if (!m || this.activeFlag) return;
    this.activeFlag = true;
    this.wake.set(this.opts.keepAwake !== false);
    this.statusTimer = setInterval(() => void this.refreshStatus(), STATUS_EVERY_MS);
    m.activate();
    this.followEvents();
    void this.refreshStatus();
    this.emit("active");
  }

  private deactivate(release: boolean): void {
    const m = this.media;
    if (!m || !this.activeFlag) return;
    this.activeFlag = false;
    this.wake.set(false);
    m.deactivate();
    this.stopEvents();
    if (this.statusTimer) clearInterval(this.statusTimer);
    this.statusTimer = null;
    this.liftDrag();
    this.queue?.cancel();
    this.clicks.cancel();
    this.dropFocusLook();
    if (release) this.releaseHeld(true);
    m.leaveRoute();
    this.emit("active");
  }

  private listen(): void {
    if (typeof document === "undefined") return;
    const on = (t: EventTarget, type: string, fn: (e: Event) => void) => {
      t.addEventListener(type, fn);
      this.off.push(() => t.removeEventListener(type, fn));
    };
    on(document, "visibilitychange", () => {
      if (document.visibilityState === "hidden") this.deactivate(true);
      else this.activate();
    });
    on(window, "pagehide", () => this.deactivate(true));
    on(window, "pageshow", (e) => {
      if ((e as PageTransitionEvent).persisted) this.activate();
    });
  }

  // ---------------------------------------------------------------- preferences and this device

  private get ns(): string {
    return this.opts.preferencesNamespace ?? "Yoyo";
  }
  private pref(name: string): string | null {
    try {
      return localStorage.getItem(this.ns + name);
    } catch {
      return null;
    }
  }
  private setPref(name: string, v: string): void {
    try {
      localStorage.setItem(this.ns + name, v);
    } catch {
      /* not kept */
    }
  }
  /** This device as the computer knows it. */
  get device(): ControlDevice {
    return { id: this.deviceId, name: (this.opts.deviceName ?? deviceName(typeof navigator === "undefined" ? "" : navigator.userAgent)).slice(0, 80) };
  }
  private get deviceId(): string {
    if (this.opts.deviceId) return this.opts.deviceId;
    let id = this.pref("DeviceId");
    if (!id || id.length > 128) {
      id = crypto.randomUUID();
      this.setPref("DeviceId", id);
    }
    return id;
  }

  // ---------------------------------------------------------------- status

  get status(): ScreenStatus | null {
    return this._status;
  }
  /** Why there is no status (the computer couldn't be reached), while there is none. */
  get statusError(): unknown {
    return this._statusError;
  }
  /** "mac", "linux", "windows"… (what an earlier answer said, the backend's hint, else "mac"). */
  get platform(): string {
    return this._status?.platform ?? knownPlatform.get(this.backend.cacheScope) ?? this.backend.platformHint ?? "mac";
  }
  get isMac(): boolean {
    return this.platform === "mac";
  }
  /** The picture can show: the computer answered, it is available, Screen Recording is granted. */
  get canShow(): boolean {
    return this._status?.available === true && this._status.screenRecording === true;
  }
  /** Input is possible at all: the picture shows and Accessibility is granted. */
  get canControl(): boolean {
    return this.canShow && this._status?.accessibility === true;
  }

  /** Asks the computer for its status now. */
  async refreshStatus(): Promise<void> {
    const m = this.media;
    if (!m) return;
    try {
      const st = await this.backend.status();
      if (this.media !== m) return;
      this.apply(st);
    } catch (e) {
      // (a session stopped meanwhile says nothing more)
      if (this.media !== m || this.handleError(e)) return;
      if (!this._status || (e as { status?: number }).status === 404) {
        this._status = null;
        this._statusError = e;
        m.canShow = false;
        m.stopFrames();
        this.picture.setShown(false);
        this.emit("status");
      }
    }
  }

  private apply(answer: ScreenStatus): void {
    const m = this.media;
    if (!m) return;
    // what the computer is and can do (an answer that doesn't say keeps what an earlier one said)
    const known = noteCapabilities(answer, this.backend.cacheScope);
    const s: ScreenStatus = known.platform && known.platform !== "mac" ? { ...known, screenRecording: true, accessibility: true } : known;
    this._status = s;
    this._statusError = null;
    if (this._displayId !== undefined && !s.displays.some((d) => d.id === this._displayId)) {
      const main = mainDisplay(s);
      if (m.displayIsMain && main?.main) this._displayId = main.id;
      else {
        this._displayId = undefined;
        m.display = undefined;
        m.restartFrames();
      }
    }
    if (this._displayId === undefined) this._displayId = mainDisplay(s)?.id;
    m.display = this._displayId;
    m.displayIsMain = this.display?.main ?? true;
    m.displayIsVirtual = this.display?.kind === "virtual";
    const effect = this.viewers.status(s.controller, s.controllerDevice, s.controllerSince, this.deviceId);
    if (effect) this.notice({ t: "tookOver", name: effect.tookOver });
    if (s.controller !== "user" || this.viewers.isViewer) this.heldByMe = false;
    m.canShow = this.canShow;
    this.picture.setShown(this.canShow);
    m.statusChanged(s);
    this.updateClipboardCapability();
    this.settle();
    this.emit("status");
    this.emit("control");
    m.updateFrames();
    m.updateConnection();
    if (this.takeWhenKnown) {
      this.takeWhenKnown = false;
      void this.takeControl();
    }
  }

  /** Shows the permission prompts on the computer (`permissionPrompted`, then a fresh status). */
  async requestPermissions(): Promise<void> {
    const r = this.backend.requestPermissions;
    if (!r) return;
    try {
      this.apply(await r.call(this.backend));
      this.notice({ t: "permissionPrompted" });
      setTimeout(() => void this.refreshStatus(), 3000);
    } catch (e) {
      if (!this.handleError(e)) this.notice({ t: "failed", error: e, during: "permissions" });
    }
  }

  private followEvents(): void {
    const b = this.backend;
    if (this.events || !b.events) return;
    const it = b.events()[Symbol.asyncIterator]();
    this.events = it;
    void (async () => {
      try {
        for (;;) {
          const { value, done } = await it.next();
          if (done || this.events !== it) break;
          this.event(value);
        }
      } catch {
        /* the subscription ended */
      }
      if (this.events === it) this.events = null;
    })();
  }

  private stopEvents(): void {
    const it = this.events;
    this.events = null;
    void it?.return?.();
  }

  private event(e: ScreenEvent): void {
    if (!this._status) return;
    if (e.type === "screen.control") {
      this._status = { ...this._status, controller: e.controller, controllerSince: e.controllerSince ?? null, controllerDevice: e.controller === "user" ? (e.controllerDevice ?? null) : null };
      const effect = this.viewers.status(e.controller, e.controllerDevice, e.controllerSince, this.deviceId);
      if (effect) this.notice({ t: "tookOver", name: effect.tookOver });
      if (e.controller !== "user" || this.viewers.isViewer) this.heldByMe = false;
      this.settle();
      this.emit("control");
    } else if (e.type === "screen.state") {
      this._status = { ...this._status, states: e.states, console: e.console ?? null };
      this.media?.statesChanged(e.states, e.console);
      this.emit("display");
    } else if (e.type === "pairing" && e.open) {
      this.notice({ t: "pairingOpen" });
    }
  }

  // ---------------------------------------------------------------- the connection

  /** The connection's phase now (live, reconnecting with why, unavailable with when to retry…). */
  phase(): Phase {
    return this.media?.phase() ?? { t: "reconnecting", reason: null };
  }
  /** A picture has been drawn (the last one stays while the stream comes back). */
  get hasPicture(): boolean {
    return this.media?.hasFrame ?? false;
  }
  /** The computer's screen is locked (its console). */
  get locked(): boolean {
    return this._status?.console?.locked === true;
  }
  /** Retry (the display was unavailable): ask again now, keeping the still. */
  retryConnection(): void {
    this.media?.retryConnection();
    void this.refreshStatus();
  }

  /** The stats line (not localized: codec, fps, the way, the playout, the sound…). Each call starts a new window. */
  statsText(): string {
    return this.media?.statsText() ?? "";
  }

  // ---------------------------------------------------------------- displays

  get displays(): Display[] {
    return this._status?.displays ?? [];
  }
  /** The display shown (the main one until another is selected). */
  get display(): Display | null {
    const s = this._status;
    return s ? (s.displays.find((d) => d.id === this._displayId) ?? mainDisplay(s)) : null;
  }
  get displayId(): number | undefined {
    return this._displayId;
  }
  selectDisplay(id: number): void {
    const m = this.media;
    if (id === this._displayId || !m) return;
    this._displayId = id;
    m.display = id;
    m.displayIsMain = this.display?.main ?? true;
    m.displayIsVirtual = this.display?.kind === "virtual";
    this.picture.displayChanged();
    m.restartFrames();
    this.emit("display");
  }

  // ---------------------------------------------------------------- the sound

  /** The computer has sound this browser can play (a speaker has something to say). */
  get hasAudio(): boolean {
    return this.media?.audioShown ?? false;
  }
  /** On (remembered: `<ns>Audio`). */
  get audioOn(): boolean {
    return this.media?.audioOn ?? true;
  }
  /** "off" / "starting" / "waiting" / "playing" / "none". */
  get audioPlaying(): string {
    return this.media?.audioPlaying ?? "off";
  }
  /** The computer is making a sound now (follows the sound itself: look at it a few times a second). */
  get audioHeard(): boolean {
    return this.media?.audioHeard ?? false;
  }
  /** How loud it plays on this device, 0…1 (remembered: `<ns>AudioVolume`). */
  get audioVolume(): number {
    return this.media?.audioVolume ?? 1;
  }
  /** At a user gesture: the browser lets the sound start. */
  setAudioOn(on: boolean): void {
    this.media?.setAudioOn(on);
  }
  setAudioVolume(v: number): void {
    this.media?.setAudioVolume(v);
    this.emit("audio");
  }
  /** No sound for now (the picture shown inside a host's page as a still-life): on again, it starts as it would when
   *  the session opens — by itself after a gesture on the page. */
  get quiet(): boolean {
    return this._quiet;
  }
  set quiet(on: boolean) {
    this._quiet = on;
    if (this.media) this.media.quiet = on;
  }
  /** A user gesture on the page: a sound that is on but couldn't start without one starts now. */
  gesture(): void {
    this.media?.gesture();
  }

  // ---------------------------------------------------------------- control

  /** Who holds the screen as this device sees it: `me`, `agent`, `other` (with its name), `free`. */
  get role(): ControlRole {
    return this.viewers.role;
  }
  get controllerSince(): number | null {
    return this._status?.controllerSince ?? null;
  }
  get explicit(): boolean {
    return this.opts.controlPolicy === "explicit";
  }
  /** Input goes from here now. */
  get controlling(): boolean {
    return this.canControl && !this._viewOnly && this._status?.controller === "user" && !this.viewers.isViewer;
  }
  /** A real input could take the screen now (not view only, not watching another device's control). */
  get canTake(): boolean {
    return this.canControl && !this._viewOnly && !this.viewers.isViewer;
  }
  /** A take is on its way. */
  get taking(): boolean {
    return this._taking !== null;
  }

  /**
   * View only (a host's full screen on a phone, a phone turned to landscape, the picture inside the host's page):
   * nothing takes the screen, control this session took goes back, a held drag is let go.
   */
  get viewOnly(): boolean {
    return this._viewOnly;
  }
  set viewOnly(on: boolean) {
    const was = this._viewOnly;
    this._viewOnly = on;
    if (on) {
      this.dropFocusLook();
      this.liftDrag();
      this.releaseHeld(false);
    }
    if (on !== was) {
      this.settle();
      this.emit("control");
    }
  }

  /**
   * The take button ("Take Control", "Take Over": another device's control too). Asked before the status came, it
   * takes the screen as soon as it does. Nothing when the screen is this device's already or can't be controlled.
   */
  takeControl(): Promise<void> {
    if (!this.media || !this._status) {
      this.takeWhenKnown = true;
      return Promise.resolve();
    }
    if (this._taking) return this._taking;
    if (!this.canControl || this.controlling) return Promise.resolve();
    return this.setControl();
  }

  /** The give-back button: the screen goes back (also control this device held before this session) and it watches
   *  again — the same picture, nothing reopened. */
  releaseControl(): void {
    this.dropFocusLook();
    this.liftDrag();
    if (this.controlling) this.heldByMe = true;
    this.releaseHeld(false);
  }

  /**
   * A real input (a touch, a click, a scroll, a key, typed text, a paste into the computer): in control `then` runs
   * now; else the session takes the screen if it may (the input policy; over an agent too: the user wins) and `then`
   * runs once it controls. Watching another device's control, or under the explicit policy, it is dropped (`nudge`).
   */
  requestInput(then?: () => void): "go" | "take" | "nudge" | "ignore" {
    const a = controlAnswer(this.controlling, this.viewers.isViewer, this.canTake, this.explicit);
    switch (a) {
      case "go":
        then?.();
        break;
      case "nudge":
        this.notice({ t: "nudge" });
        break;
      case "take":
        this.takeByInput = true;
        void this.setControl(then);
        break;
    }
    return a;
  }

  /** While a take is on its way: `fn` runs once it controls (the click of the press that took it). false: no take. */
  afterTaken(fn: () => void): boolean {
    if (!this._taking) return false;
    this.afterTake.push(fn);
    return true;
  }

  /** The first finger came down (`down`) on a surface of the picture, or the last one lifted. Not in control: the
   *  touch takes the screen (watching another device's control: only the take button does). `deferTake`: a touch that
   *  may be a pinch (zooming isn't input), taken later by what it turns out to be. */
  fingers(down: boolean, deferTake = false): void {
    if (!this.media) return;
    if (down) {
      this.media.gesture();
      this.picture.wakePointer();
      this.dropFocusLook();
      if (!this.controlling) {
        if (!deferTake || this.viewers.isViewer) this.requestInput();
        return;
      }
      this.media.touchBegan();
      return;
    }
    this.media.touchEnded();
  }

  /** A press / release of a mouse button on the picture (interactive playback while it is down). */
  pressed(down: boolean): void {
    if (down) this.media?.touchBegan();
    else this.media?.touchEnded();
  }

  private setControl(then?: () => void): Promise<void> {
    if (then) this.afterTake.push(then);
    if (this._taking) return this._taking;
    const m = this.media;
    if (!m) {
      this.afterTake = [];
      return Promise.resolve();
    }
    const byInput = this.takeByInput;
    this.takeByInput = false;
    const take = (async () => {
      try {
        const st = await m.control("user", this.device);
        if (!st) return;
        const effect = this.viewers.took(st.controller, st.controllerDevice, st.controllerSince, this.deviceId);
        if (effect) this.notice({ t: "tookOver", name: effect.tookOver });
        this.heldByMe = st.controller === "user" && !this.viewers.isViewer;
        this.apply(st);
        if (this._viewOnly || !this.activeFlag) {
          this.releaseHeld(false);
          return;
        }
        // what asked for control goes now (a key typed, a click made while the take was on its way)
        const waiting = this.afterTake;
        this.afterTake = [];
        if (this.controlling) for (const f of waiting) f();
        if (this.heldByMe) this.notice({ t: "took", byInput });
      } catch (e) {
        if (this.media !== m || this.handleError(e)) return;
        this.notice({ t: "failed", error: e, during: "control" });
        this.emit("control");
        void this.refreshStatus();
      } finally {
        this._taking = null;
        this.afterTake = [];
        this.emit("control");
      }
    })();
    this._taking = take;
    this.emit("control");
    return take;
  }

  /** Gives the screen back if this session took it (`leaving`: the page may be going away — keepalive). */
  private releaseHeld(leaving: boolean): void {
    const m = this.media;
    if (!this.heldByMe || !m) return;
    this.heldByMe = false;
    const route = m.way;
    void m.control("none", this.device, leaving, route).catch(() => {});
    if (this._status?.controller === "user") this._status = { ...this._status, controller: "none", controllerDevice: null };
    this.settle();
    this.emit("control");
  }

  /** Not in control: what was on its way stops (interactive playback, queued input, sticky modifiers). */
  private settle(): void {
    if (this.controlling) return;
    this.media?.interactivity.reset();
    this.queue?.cancel();
    this.clicks.cancel();
    if (this._modifiers.size) {
      this._modifiers.clear();
      this.emit("modifiers");
    }
  }

  // ---------------------------------------------------------------- input (points are the display's 0…1)

  /** One input as it is (the display shown added to a pointer's). Goes only in control. */
  send(i: Input): void {
    const q = this.queue;
    if (!q) return;
    const withDisplay = i.display === undefined && this._displayId !== undefined && i.type !== "type" && i.type !== "key" ? { ...i, display: this._displayId } : i;
    q.input(withDisplay);
  }

  /** The sticky modifiers (a key bar's ⌘ ⇧ ⌥ ⌃): the next click or key carries them, then they go. */
  get modifiers(): ReadonlySet<Modifier> {
    return this._modifiers;
  }
  toggleModifier(m: Modifier): void {
    if (this._modifiers.has(m)) this._modifiers.delete(m);
    else this._modifiers.add(m);
    this.emit("modifiers");
  }
  /** The armed modifiers, disarmed, merged with `withMods` (in ⌘ ⇧ ⌥ ⌃ order). */
  takeModifiers(withMods: Modifier[] = []): Modifier[] {
    const all = [...new Set([...withMods, ...this._modifiers])];
    if (this._modifiers.size) {
      this._modifiers.clear();
      this.emit("modifiers");
    }
    return ORDER.filter((m) => all.includes(m));
  }
  /** `m` with the armed modifiers (still armed). */
  withSticky(m: Modifier[]): Modifier[] {
    return [...new Set([...m, ...this._modifiers])];
  }

  /** A click (a trackpad's tap, a finger's on the picture) at `p`, in control. */
  click(kind: "click" | "doubleClick" | "rightClick", p: Point): void {
    if (!this.controlling) return;
    this.send({ type: kind, x: p.x, y: p.y, ...mods(this.takeModifiers()) });
    if (kind !== "rightClick") this.lookAtFocus();
    this.picture.moveLocalPointer(p);
  }

  /** A mouse's click with its `detail` (a double click goes as one `doubleClick`: screen-web's ClickGate). */
  mouseClick(p: Point, detail: number, withMods: Modifier[]): void {
    this.clicks.click(p.x, p.y, detail, this.takeModifiers(withMods), performance.now());
    this.lookAtFocus();
    if (this.clickTimer) clearTimeout(this.clickTimer);
    const d = this.clicks.deadline;
    if (d !== null) this.clickTimer = setTimeout(() => this.clicks.tick(performance.now()), Math.max(0, d - performance.now()) + 5);
  }

  /** A mouse's right click at `p`. */
  rightClick(p: Point, withMods: Modifier[] = []): void {
    this.clicks.flush();
    this.send({ type: "rightClick", x: p.x, y: p.y, ...mods(this.takeModifiers(withMods)) });
    this.picture.moveLocalPointer(p);
  }

  /** A click waiting for its double goes now (before another input). */
  flushClicks(): void {
    this.clicks.flush();
  }

  /** The pointer to `p` (`button`: held, a drag). */
  move(p: Point, button?: "left"): void {
    if (!this.controlling) return;
    this.queue?.move(p.x, p.y, this._displayId, button);
  }

  /** A trackpad's scroll step (its delta and velocity in fractions of the display) at `p`. */
  scroll(step: ScrollStep, p: Point): void {
    if (!this.controlling) return;
    const d = this.picture.displaySize();
    const v = TwoFingerScroll.capped({ x: step.velocity.x * d.width, y: step.velocity.y * d.height });
    this.queue?.scroll(step.delta.x * d.width, step.delta.y * d.height, p.x, p.y, this._displayId, step.phase, v.x, v.y);
    this.picture.moveLocalPointer(p);
  }

  /** A scroll in the display's points at `p` (a wheel, a finger), with its phase and velocity when it has them. */
  scrollBy(dx: number, dy: number, p: Point, phase?: ScrollStep["phase"], vx?: number, vy?: number, movePointer = false): void {
    if (!this.controlling) return;
    this.queue?.scroll(dx, dy, p.x, p.y, this._displayId, phase, vx, vy);
    if (movePointer) this.picture.moveLocalPointer(p);
  }

  /** An input that isn't a held touch went (a wheel's step): playback stays interactive for a moment. */
  pulse(): void {
    this.media?.keySent();
  }

  /** A live drag's step: `down` / `up` in order with everything else, the held moves merged. */
  drag(step: DragStep): void {
    if (step.t === "down") {
      if (!this.controlling) return;
      this.dragHeld = { display: this._displayId, p: step.at };
      this.send({ type: "down", x: step.at.x, y: step.at.y, ...mods(this.takeModifiers()) });
    } else if (step.t === "move") {
      if (!this.dragHeld) return;
      this.dragHeld.p = step.at;
      this.queue?.move(step.at.x, step.at.y, this.dragHeld.display ?? this._displayId, "left");
    } else {
      const held = this.dragHeld;
      if (!held) return;
      this.dragHeld = null;
      this.send({ type: "up", x: step.at.x, y: step.at.y, ...(held.display !== undefined ? { display: held.display } : {}) });
    }
    this.picture.moveLocalPointer(step.at);
  }

  /** The session stops mid-drag: `up` goes now, past the queue (best effort). */
  private liftDrag(): void {
    const held = this.dragHeld;
    this.dragHeld = null;
    const m = this.media;
    if (!held || !m) return;
    const up: Input = { type: "up", x: held.p.x, y: held.p.y, ...(held.display !== undefined ? { display: held.display } : {}) };
    const link = m.linkInput((e) => this.inputFailed(e));
    try {
      if (link) link(up);
      else void m.deliver(up).catch(() => {});
    } catch {
      /* best effort */
    }
  }

  /** A named key (`escape`, `tab`, `left`…; docs/PROTOCOL.md) with the sticky modifiers — a real input (takes the
   *  screen under the input policy). */
  key(name: string): void {
    if (!this.controlling) {
      if (this.canTake) this.requestInput(() => this.key(name));
      return;
    }
    this.media?.keySent();
    this.send({ type: "key", key: name, ...mods(this.takeModifiers()) });
  }

  /** A key from the keyboard (screen-web's `keyInput`), in control, with the sticky modifiers. */
  keyInput(k: Input): void {
    this.clicks.flush();
    this.media?.keySent();
    this.send({ ...k, ...mods(this.takeModifiers((k as { modifiers?: Modifier[] }).modifiers ?? [])) });
  }

  /** Text, as typed, in control. */
  type(text: string): void {
    this.clicks.flush();
    this.media?.keySent();
    this.send({ type: "type", text });
  }

  /** A plain character with a sticky modifier armed: the shortcut (⌘C), in control. */
  shortcut(ch: string): void {
    const shifted = ch !== ch.toLowerCase() && ch === ch.toUpperCase();
    const name = ch === " " ? "space" : ch === "\t" ? "tab" : ch.toLowerCase();
    const m = this.takeModifiers(shifted ? ["shift"] : []);
    this.media?.keySent();
    this.send({ type: "key", key: name, ...mods(m) });
  }

  /** The platform's paste key (⌘V, Ctrl+V; Shift+Insert on Linux), in control. */
  paste(): void {
    this.media?.keySent();
    this.send(this.isMac ? PASTE_KEY.mac : this._status?.platform === "linux" ? PASTE_KEY.linux : PASTE_KEY.windows);
  }

  /** When input last waited for someone else (ms, `performance.now()`): its notice comes again after a quiet spell. */
  private lastElsewhere = -Infinity;

  private inputFailed(e: unknown): void {
    if (this.handleError(e)) return;
    const elsewhere = inputElsewhere(e);
    if (elsewhere) {
      const now = performance.now();
      if (now - this.lastElsewhere >= 4000) this.notice({ t: "elsewhere", ...elsewhere });
      this.lastElsewhere = now;
      return;
    }
    const device = controlledElsewhere(e);
    if (device) {
      const effect = this.viewers.refused(device);
      if (effect) this.notice({ t: "tookOver", name: effect.tookOver });
      this.heldByMe = false;
      this.settle();
      this.emit("control");
      void this.refreshStatus();
      return;
    }
    if ((e as { status?: number }).status === 409) {
      this.heldByMe = false;
      if (this._status?.controller === "user") this._status = { ...this._status, controller: "none" };
      this.settle();
      this.emit("control");
      this.notice({ t: "noLongerControl" });
      void this.refreshStatus();
      return;
    }
    this.notice({ t: "failed", error: e, during: "input" });
  }

  private handleError(e: unknown): boolean {
    try {
      return this.opts.handleError?.(e) === true;
    } catch {
      return false;
    }
  }

  // ---------------------------------------------------------------- the focus (a soft keyboard)

  /** After a click: whether the focused element takes typing (`editableFocused`), looked at a few times. */
  private lookAtFocus(): void {
    this.dropFocusLook();
    if (this.opts.autoKeyboard === false || this.focusUnsupported || !this.controlling || !this.backend.focus || !this.shouldLookAtFocus()) return;
    const look = { cancelled: false };
    this.focusLook = look;
    void (async () => {
      let waited = 0;
      for (const at of FOCUS_LOOKS_MS) {
        await new Promise((r) => setTimeout(r, at - waited));
        waited = at;
        if (look.cancelled || !this.media) return;
        let f: { editable: boolean } | null = null;
        try {
          f = await this.media.focus();
        } catch (e) {
          const st = (e as { status?: number }).status;
          if (st === 404 || st === 403 || st === 501) this.focusUnsupported = true;
          return;
        }
        if (look.cancelled) return;
        if (f?.editable) {
          if (this.controlling && this.activeFlag) this.notice({ t: "editableFocused" });
          return;
        }
      }
    })();
  }

  /** Stops looking at the focus (a finger came down, the keyboard came up). */
  dropFocusLook(): void {
    if (this.focusLook) this.focusLook.cancelled = true;
    this.focusLook = null;
  }

  // ---------------------------------------------------------------- the clipboard

  /** The computer's clipboard (its summary, loaded on demand; null: none — `features.clipboard`, else the Mac's). */
  get clipboard(): ClipboardState | null {
    return this._clipboard;
  }
  /** The clipboard works here (the computer has one, the backend reaches it, it answered). */
  get clipboardOn(): boolean {
    return this._clipboardOn;
  }

  private updateClipboardCapability(): void {
    const b = this.backend;
    const features = this._status?.features ?? knownFeatures.get(b.cacheScope);
    const has = !!b.clipboard && (features?.clipboard ?? this.isMac);
    if (has && !this._clipboard) {
      this._clipboard = ClipboardState.of(b);
      this.unobserveClipboard = this._clipboard.observe((st) => {
        this._clipboardOn = clipboardSupported(st.status !== null, st.error);
        this.emit("clipboard");
      });
      this._clipboard.refresh();
    } else if (!has && this._clipboard) {
      this.unobserveClipboard?.();
      this.unobserveClipboard = null;
      this._clipboard = null;
      this._clipboardOn = false;
      this.emit("clipboard");
    }
  }

  /**
   * Something onto the computer's clipboard (`putClipboard`); `paste`: text goes in with the paste key right after —
   * a real input (watching, it takes the screen first; `pasted` when the key went). Resolves to what happened:
   * `pasting` (the key goes, or will once the screen is this device's), `copied` (on the computer's clipboard only: the
   * screen can't be taken from here), `sent` (files: where they were saved). Throws what the backend threw.
   */
  async putClipboard(put: ClipboardPut, paste = false, pasted?: () => void): Promise<{ t: "pasting" | "copied" | "sent"; response: ClipboardPutResponse }> {
    const b = this.backend;
    if (!b.putClipboard) throw new Error("the backend has no putClipboard");
    const r = await b.putClipboard(put, () => {});
    this._clipboard?.set(r);
    if (paste && "text" in put) {
      if (this.controlling || this.canTake) {
        this.requestInput(() => {
          this.paste();
          pasted?.();
        });
        return { t: "pasting", response: r };
      }
      return { t: "copied", response: r };
    }
    return { t: "sent", response: r };
  }

  /** The computer's clipboard now (loaded fresh) and what copying it here means (`ClipboardActions.copyMove`). */
  async copyFromComputer(): Promise<{ status: ClipboardStatus; move: ReturnType<typeof ClipboardActions.copyMove> }> {
    const state = this._clipboard;
    if (!state) throw new Error("no clipboard");
    const status = await state.load(true);
    return { status, move: ClipboardActions.copyMove(status) };
  }
}

const mods = (m: Modifier[]): { modifiers?: Modifier[] } => (m.length ? { modifiers: m } : {});

/** This browser's clipboard: an image as a file (when `files`), else its text. Throws when the browser refuses. */
export async function readBrowserClipboard(files: boolean): Promise<{ text?: string | null; files?: File[] }> {
  const c = navigator.clipboard;
  if (files && c?.read) {
    try {
      const items = await c.read();
      for (const item of items) {
        const type = item.types.find((t) => t.startsWith("image/"));
        if (type) {
          const blob = await item.getType(type);
          return { files: [new File([blob], `image.${type.split("/")[1] ?? "png"}`, { type })] };
        }
      }
      const text = items.find((i) => i.types.includes("text/plain"));
      if (text) return { text: await (await text.getType("text/plain")).text() };
    } catch {
      /* fall back to the text */
    }
  }
  return { text: await c.readText() };
}
