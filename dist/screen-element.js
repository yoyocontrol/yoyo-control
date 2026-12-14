import { hasVideoDecoder, phaseText, resetField } from "@yoyocontrol/screen-web";
import { ClipboardActions, ClipboardHints, ClipboardMarks, DEFAULT_FILE_LIMIT, HINT_DURATION_MS } from "./clipboard-model.js";
import { GestureHints, Loupe, pageLayout } from "./gestures.js";
import { ICONS } from "./icons.js";
import { Drop } from "./drop.js";
import { KeyInput } from "./key-input.js";
import { LoupeView } from "./loupe.js";
import { PictureInput } from "./picture-input.js";
import { readBrowserClipboard, YoyoScreenSession } from "./screen-session.js";
import { soundBadge } from "./session.js";
import { Words } from "./strings.js";
import { COMMON, SCREEN_STYLE, THEME } from "./styles.js";
import { TrackpadGestures } from "./trackpad.js";
import { ControlModel, controlPill } from "./viewer.js";
import { tagNames } from "./clipboard-element.js";
const CHROME_FADE_MS = 3000;
const KEY_HOLD_MS = 500;
const coarse = () => typeof matchMedia === "function" && matchMedia("(pointer: coarse)").matches;
/** A touch screen too (an iPad with a trackpad, a touch laptop): focusing a text field may bring up its soft keyboard. */
const touchCapable = () => (typeof navigator !== "undefined" && navigator.maxTouchPoints > 0) || (typeof matchMedia === "function" && matchMedia("(any-pointer: coarse)").matches);
const reducedMotion = () => typeof matchMedia === "function" && matchMedia("(prefers-reduced-motion: reduce)").matches;
const reducedTransparency = () => typeof matchMedia === "function" && (matchMedia("(prefers-reduced-transparency: reduce)").matches || matchMedia("(prefers-contrast: more)").matches);
function el(tag, cls, html) {
    const e = document.createElement(tag);
    if (cls)
        e.className = cls;
    if (html !== undefined)
        e.innerHTML = html;
    return e;
}
function place(e, r) {
    const s = e.style;
    s.left = `${r.x}px`;
    s.top = `${r.y}px`;
    s.width = `${r.width}px`;
    s.height = `${r.height}px`;
}
function errorText(e, words) {
    if (e instanceof Error && e.message)
        return e.message;
    const status = e?.status;
    return typeof status === "number" ? words.t("httpStatus", { code: status }) : String(e);
}
export class YoyoScreenElement extends HTMLElement {
    _backend = null;
    _host = {};
    words = new Words();
    built = false;
    root;
    // views
    stage;
    probe;
    pad;
    padHint;
    clip;
    dim;
    overlay;
    pbadge;
    loupe;
    fsButton;
    badges;
    badge;
    vpill;
    cpill;
    snd;
    vol;
    sndTimer = null;
    hintPill;
    zoomHint;
    stats;
    conn;
    spinner;
    note;
    empty;
    bar;
    lead;
    trail;
    buttons;
    toastEl;
    keys;
    keybar;
    keybarButtons = new Map();
    clipKeys = [];
    filePicker;
    scrim;
    sheet;
    menu;
    // the headless session and its input (one per backend)
    ss = null;
    pictureInput = null;
    keyInput = null;
    unsubscribe = [];
    /** The display rendered last (a new one renders the page; a state of the same one only its button). */
    displayShown;
    /** What `yoyo-control` said last (said again only when it changes). */
    controlSaid = "";
    trackpad;
    // state
    fullScreen = false;
    desktopFull = false;
    /** The host's picture alone in the element's box (`immersive`). */
    immersiveOn = false;
    /** The picture and nothing else, inside the host's own page (`bare`). */
    bareOn = false;
    /** The host's take, asked before the status came: taken as soon as it does. */
    takeWhenKnown = false;
    mode = "mouse";
    lensScale = 1;
    zoomedBefore = false;
    layoutBox = { picture: { x: 0, y: 0, width: 0, height: 0 }, pad: null, wide: false, phoneLandscape: false };
    hostRect = null;
    padPointers = new Set();
    chromeFade = null;
    toastTimer = null;
    hintTimer = null;
    hint = null;
    wasMac = true;
    wasActive = false;
    clipboardShown = false;
    macCountKnown = null;
    marks = new ClipboardMarks();
    clipboardBusy = false;
    phoneHintAsked = false;
    statsTimer = null;
    resize = null;
    layoutQueued = false;
    off = [];
    /** The computer this page shows. Setting it (re)starts the page. */
    get backend() {
        return this._backend;
    }
    set backend(b) {
        if (b === this._backend)
            return;
        this.stop();
        this._backend = b;
        if (this.isConnected && b)
            this.start();
    }
    /** The app around the page: theme, words, errors, preferences. */
    get host() {
        return this._host;
    }
    set host(h) {
        this._host = h ?? {};
        this.words = new Words(this._host);
        this.words.mac = this.isMac;
        this.applyTheme();
        this.ss?.setOptions(this.sessionOptions());
        if (this.built)
            this.relabel();
    }
    /** The headless session under the page (null before a backend): its state, its commands, its picture. */
    get session() {
        return this.ss;
    }
    connectedCallback() {
        if (!this.built)
            this.build();
        this.applyTheme();
        if (this._backend && !this.ss)
            this.start();
    }
    disconnectedCallback() {
        this.stop();
    }
    // ---------------------------------------------------------------- public
    static observedAttributes = ["immersive", "bare"];
    attributeChangedCallback(name, _was, value) {
        if (name === "immersive")
            this.setImmersive(value !== null);
        else if (name === "bare")
            this.setBare(value !== null);
    }
    /**
     * The picture and nothing else, for a host that shows it inside its own page (also the `bare` attribute): no pill,
     * buttons, dock, hints or toasts, no input (the element lets pointers through to the host), the keys never focused,
     * the computer's sound not started (it starts when `bare` goes off, as the page opening would). Control this page
     * held is given back as it goes on. Off again: the page as it was set (`immersive`, the control policy), on the same
     * stream.
     */
    get bare() {
        return this.bareOn;
    }
    set bare(on) {
        this.setBare(!!on);
    }
    /** The pill's button from the host's own ("Take over" on its page): takes the screen as that button does (a touch
     *  device leaves `immersive` for the page's trackpad and keys, `yoyo-immersive` says so). Asked before the page knows
     *  the computer, it takes it as soon as it does. Nothing while `bare`, or when the screen is this page's already. */
    takeControl() {
        if (this.bareOn)
            return;
        if (!this.ss || !this.status) {
            this.takeWhenKnown = true;
            return;
        }
        if (!this.canControl || this.controlling || this.ss.taking)
            return;
        this.takeControlTapped();
    }
    /** Where the picture is in the element (px, the element's own coordinates), laid out at its current size now — a
     *  host animating the element between two boxes reads it after the change, before the next frame. */
    get pictureRect() {
        this.layout();
        const r = this.layoutBox.picture;
        return { x: r.x, y: r.y, width: r.width, height: r.height };
    }
    /** The picture's own size in px (0 × 0 before the first). */
    get pictureSize() {
        return { ...this.imageSize };
    }
    /**
     * The picture alone in the element's box, as full screen shows it, without asking the browser for full screen: for
     * a host whose page is the whole view already (also the `immersive` attribute). A touch device: view only, as full
     * screen is there (the pill's button leaves it into control). A mouse: the control policy stays as it is. The
     * button that leaves full screen leaves it; `yoyo-immersive` (`detail: { on: false, by: "exit" | "control" }`) says
     * so when the page left by itself (not when the host set it).
     */
    get immersive() {
        return this.immersiveOn;
    }
    set immersive(on) {
        this.setImmersive(!!on);
    }
    /** Shows / hides the stats line (a three-finger tap does it on touch devices). */
    toggleStats() {
        this.stats.hidden = !this.stats.hidden;
        if (!this.stats.hidden) {
            this.ss?.statsText();
            this.stats.textContent = " … ";
        }
        this.updateStatsTimer();
    }
    /** The gesture card for the current mode. */
    showGestures() {
        this.openCard();
    }
    // ---------------------------------------------------------------- the session's state, as the page reads it
    get status() {
        return this.ss?.status ?? null;
    }
    get statusError() {
        return this.ss?.statusError ?? null;
    }
    refreshStatus() {
        return this.ss?.refreshStatus() ?? Promise.resolve();
    }
    get currentDisplay() {
        return this.ss?.display ?? null;
    }
    get canShow() {
        return this.ss?.canShow ?? false;
    }
    get canControl() {
        return this.ss?.canControl ?? false;
    }
    /** Taps and keys go to the computer. */
    get controlling() {
        return this.ss?.controlling ?? false;
    }
    /** A real input would take the screen now (not view only, not watching another device's control). */
    get canTake() {
        return this.ss?.canTake ?? false;
    }
    get viewOnly() {
        return this.bareOn || this.fullScreen || this.layoutBox.phoneLandscape || (this.immersiveOn && this.mode !== "mouse");
    }
    /** The picture alone with a mouse (still to the control policy): full screen there, or the host's `immersive`. */
    get alone() {
        return this.bareOn || this.desktopFull || (this.immersiveOn && this.mode === "mouse");
    }
    /** `host.controlPolicy: "explicit"`: only the pill's button takes the screen. */
    get explicit() {
        return this._host.controlPolicy === "explicit";
    }
    /** A finger on the picture clicks where it lands: touch mode, and mouse mode on a device with a touch screen too (an
     *  iPad, a touch laptop: the mouse clicks, drags and scrolls as always, a finger taps, drags and scrolls with two). */
    get directTouch() {
        return this.mode !== "trackpad";
    }
    get activeFlag() {
        return this.ss?.active ?? false;
    }
    // ---------------------------------------------------------------- setup
    get ns() {
        return this._host.preferencesNamespace ?? "Yoyo";
    }
    pref(name) {
        try {
            return localStorage.getItem(this.ns + name);
        }
        catch {
            return null;
        }
    }
    setPref(name, v) {
        try {
            localStorage.setItem(this.ns + name, v);
        }
        catch {
            /* not kept */
        }
    }
    get isMac() {
        return this.ss ? this.ss.isMac : (this._backend?.platformHint ?? "mac") === "mac";
    }
    sessionOptions() {
        const h = this._host;
        return {
            preferencesNamespace: this.ns,
            deviceId: h.deviceId ?? null,
            deviceName: h.deviceName ?? null,
            controlPolicy: h.controlPolicy ?? "input",
            keepAwake: h.keepAwake !== false,
            autoKeyboard: h.autoKeyboard !== false,
            handleError: (e) => this.handleError(e),
        };
    }
    applyTheme() {
        for (const [k, v] of Object.entries(this._host.theme ?? {}))
            this.style.setProperty(`--yoyo-${k}`, v);
        const cs = this._host.colorScheme;
        if (cs)
            this.setAttribute("color-scheme", cs);
        else
            this.removeAttribute("color-scheme");
    }
    build() {
        this.built = true;
        this.root = this.attachShadow({ mode: "open" });
        const style = el("style");
        style.textContent = THEME + COMMON + SCREEN_STYLE;
        const page = el("div", "page");
        page.setAttribute("part", "page");
        this.probe = el("div", "probe");
        this.stage = el("div", "stage");
        this.pad = el("div", "pad");
        this.padHint = el("div", "pad-hint");
        this.pad.append(this.padHint);
        this.clip = el("div", "clip");
        // (the picture itself — its canvas and the pointer — is the session's, put in here as the page starts; the dimmer
        // and the loupe go between the picture and the pointer)
        this.dim = el("div", "dim");
        this.loupe = new LoupeView();
        this.loupe.onMagnification = (m) => {
            this.lensScale = m;
            this.ss?.picture.setPointerScale(m);
        };
        this.overlay = el("div", "overlay");
        this.pbadge = el("div", "pbadge");
        this.pbadge.hidden = true;
        this.overlay.append(this.pbadge);
        this.fsButton = this.roundButton("enterFull", () => this.toggleFullScreen());
        this.fsButton.classList.add("fs", "glass");
        this.clip.append(this.overlay);
        this.badges = el("div", "badges");
        this.badge = el("div", "badge glass");
        this.vpill = el("div", "vpill glass");
        this.vpill.hidden = true;
        // built once (a render between a press and its click mustn't replace the button); its touches are its own, not
        // the trackpad's or the picture's under it
        this.vpill.innerHTML = `<span class="icon"></span><span class="name"></span><span class="sep">·</span><button type="button" class="take"></button>`;
        // (the stage cancels a touch's default, which would cost the button its click)
        this.vpill.addEventListener("pointerdown", (e) => e.stopPropagation());
        this.vpill.addEventListener("touchstart", (e) => e.stopPropagation(), { passive: true });
        this.vpill.querySelector("button").addEventListener("click", (e) => {
            e.stopPropagation();
            this.takeControlTapped();
        });
        // in control under the explicit policy: the same pill, with the button that gives the screen back
        this.cpill = el("div", "vpill mine glass");
        this.cpill.hidden = true;
        this.cpill.innerHTML = `<span class="icon">${ICONS.handTap}</span><span class="name"></span><span class="sep">·</span><button type="button" class="stop"></button>`;
        this.cpill.addEventListener("pointerdown", (e) => e.stopPropagation());
        this.cpill.addEventListener("touchstart", (e) => e.stopPropagation(), { passive: true });
        this.cpill.querySelector("button").addEventListener("click", (e) => {
            e.stopPropagation();
            this.stopControlTapped();
        });
        // where the dock is away (the picture alone): the sound beside the pill — is the computer heard now, and its switch
        // (with, while the sound is on, how loud it plays here: a slider)
        this.snd = el("div", "snd glass");
        this.snd.hidden = true;
        this.snd.innerHTML = `<button type="button" class="tog"><span class="icon"></span><span class="name"></span></button><input type="range" class="vol" min="0" max="100" step="1">`;
        this.vol = this.snd.querySelector(".vol");
        for (const type of ["pointerdown", "mousedown", "click", "dblclick", "wheel", "keydown", "keyup"])
            this.snd.addEventListener(type, (e) => e.stopPropagation());
        // (a finger on the slider is the slider's: the stage under it would take the touch for the picture)
        for (const type of ["touchstart", "touchmove", "touchend"])
            this.snd.addEventListener(type, (e) => e.stopPropagation(), { passive: true });
        this.snd.querySelector(".tog").addEventListener("click", () => {
            this.toggleSound();
            this.showChrome();
        });
        this.vol.addEventListener("input", () => {
            this.ss?.setAudioVolume(Number(this.vol.value) / 100);
            this.showChrome();
        });
        // (let go: the keys are the computer's again, not the slider's)
        this.vol.addEventListener("change", () => this.vol.blur());
        this.badges.append(this.badge, this.vpill, this.cpill, this.snd);
        this.hintPill = el("button", "hint glass");
        this.hintPill.addEventListener("click", () => this.hintTapped());
        this.zoomHint = el("div", "hint zhint glass");
        this.stats = el("div", "stats");
        this.stats.hidden = true;
        this.conn = el("div", "conn glass");
        this.conn.hidden = true;
        this.spinner = el("div", "spinner", `<div class="spin"></div>`);
        this.spinner.hidden = true;
        this.note = el("div", "note glass");
        this.note.hidden = true;
        this.empty = el("div", "empty");
        this.empty.hidden = true;
        this.stage.append(this.pad, this.clip, this.fsButton, this.badges, this.hintPill, this.zoomHint, this.stats, this.conn, this.spinner, this.note, this.empty);
        // the dock: one glass capsule, close | mode, keyboard, more (gestures, display, clipboard, sound, full screen are
        // in the More menu: the picture stays the page)
        this.bar = el("div", "bar dock glass");
        this.lead = el("div", "group");
        this.trail = el("div", "group");
        this.buttons = {
            close: this.roundButton("close", () => this.close()),
            help: this.roundButton("question", () => this.openCard()),
            mode: this.roundButton("trackpad", () => this.switchMode()),
            display: this.roundButton("display", (b) => this.openDisplayMenu(b)),
            clipboard: this.roundButton("clipboard", (b) => this.openClipboardMenu(b)),
            sound: this.roundButton("speaker", () => this.toggleSound()),
            keyboard: this.roundButton("keyboard", () => this.toggleKeyboard()),
            more: this.roundButton("more", (b) => this.openMoreMenu(b)),
        };
        this.lead.append(this.buttons.close);
        this.trail.append(this.buttons.mode, this.buttons.keyboard, this.buttons.more);
        this.bar.append(this.lead, el("span", "divider"), this.trail);
        this.bar.addEventListener("pointerdown", (e) => e.stopPropagation());
        this.toastEl = el("div", "toast glass");
        this.toastEl.setAttribute("role", "status");
        this.keys = el("textarea", "keys");
        for (const [k, v] of Object.entries({ autocapitalize: "off", autocomplete: "off", autocorrect: "off", spellcheck: "false", "aria-hidden": "true", enterkeyhint: "enter", tabindex: "-1" }))
            this.keys.setAttribute(k, v);
        this.keybar = el("div", "keybar");
        this.keybar.hidden = true;
        this.buildKeyBar();
        this.filePicker = el("input");
        this.filePicker.type = "file";
        this.filePicker.multiple = true;
        this.filePicker.hidden = true;
        this.filePicker.addEventListener("change", () => this.picked());
        this.scrim = el("div", "scrim");
        this.scrim.hidden = true;
        this.scrim.addEventListener("click", () => this.closeOverlays());
        this.sheet = el("div", "sheet");
        this.sheet.hidden = true;
        this.sheet.setAttribute("role", "dialog");
        this.menu = el("div", "menu glass");
        this.menu.hidden = true;
        this.menu.setAttribute("role", "menu");
        page.append(this.probe, this.stage, this.bar, this.toastEl, this.keys, this.keybar, this.filePicker, this.scrim, this.sheet, this.menu);
        this.root.append(style, page);
        this.trackpad = new TrackpadGestures(this.trackpadHost());
        this.wireEvents();
        this.relabel();
    }
    roundButton(icon, action) {
        const b = el("button", "round", ICONS[icon]);
        b.type = "button";
        b.addEventListener("click", (e) => {
            e.stopPropagation();
            this.ss?.gesture();
            action(b);
        });
        return b;
    }
    setIcon(b, icon) {
        const dot = b.querySelector(".dot");
        b.innerHTML = ICONS[icon];
        if (dot)
            b.append(dot);
    }
    /** Words that follow the language and whose computer it is. */
    relabel() {
        const w = this.words;
        w.mac = this.isMac;
        const label = (b, key) => {
            b.setAttribute("aria-label", w.t(key));
            b.title = w.t(key);
        };
        label(this.buttons.close, "close");
        label(this.buttons.help, "gestures");
        label(this.buttons.display, "display");
        label(this.buttons.clipboard, "clipboard");
        label(this.buttons.keyboard, "keyboard");
        label(this.buttons.more, "more");
        this.ss?.picture.canvas.setAttribute("aria-label", w.c("pictureLabel"));
        this.updateModeButton();
        this.updateSoundButton();
        this.updateFsButton();
        this.relabelKeyBar();
    }
    // ---------------------------------------------------------------- lifecycle
    start() {
        const backend = this._backend;
        if (!backend || this.ss)
            return;
        this.mode = coarse() ? (this.pref("TouchMode") === "touch" ? "touch" : "trackpad") : "mouse";
        const ss = new YoyoScreenSession(backend, this.sessionOptions());
        this.ss = ss;
        this.wasMac = ss.isMac;
        this.words.mac = ss.isMac;
        ss.quiet = this.bareOn;
        ss.viewOnly = this.viewOnly;
        ss.shouldLookAtFocus = () => this.mode !== "mouse" && !this.layoutBox.wide && !this.isKeyboardUp;
        // the picture: the session's canvas and pointer in the clip (it has the picture's shape), the dimmer and the loupe
        // between them
        const pic = ss.picture;
        pic.fit = "fill";
        pic.mount(this.clip);
        pic.insertUnderPointer(this.dim);
        pic.insertUnderPointer(this.loupe.canvas);
        pic.setPointerScale(this.lensScale);
        pic.canvas.setAttribute("aria-label", this.words.c("pictureLabel"));
        pic.pointerFallback = () => (this.controlling ? this.trackpad.pointer : null);
        pic.onPointerSent = (p) => (this.trackpad.pointer = p);
        const unPicture = pic.subscribe((c) => {
            if (c === "frame") {
                // (the loupe uploads the canvas anew at its next draw)
                if (this.loupe.visible)
                    this.loupe.setSource(pic.canvas);
            }
            else if (c === "size")
                this.pictureArrived();
            else if (c === "zoom") {
                if (pic.zoom.zoomed !== this.zoomedBefore)
                    this.hideZoomHint();
                this.zoomedBefore = pic.zoom.zoomed;
            }
            else if (c === "pointer") {
                this.updateLoupe();
                this.updatePointerBadge();
            }
        });
        this.pictureInput = new PictureInput(ss, {
            directTouch: () => this.directTouch,
            penIsFinger: () => this.mode !== "mouse",
            rightClick: () => this.mode === "mouse",
            otherFingers: () => this.trackpad.count,
            fingers: (down, deferTake) => this.touches(down, deferTake),
            clicked: (p) => this.showClick(p),
            tapped: () => this.pictureTapped(),
            zoomed: () => this.vibrate(6),
            activity: (kind) => {
                if (kind === "move" ? this.alone : kind === "touch" ? this.viewOnly || this.alone : this.viewOnly)
                    this.showChrome();
            },
            mousePressed: () => this.refocusKeys(true, true),
        });
        this.keyInput = new KeyInput(ss, this.keys);
        this.keyInput.sent = () => this.hideHint();
        this.unsubscribe = [unPicture, ss.subscribe((c) => ss === this.ss && this.changed(c)), ss.onNotice((n) => ss === this.ss && this.noticed(n))];
        this.resize = new ResizeObserver(() => this.queueLayout());
        this.resize.observe(this);
        this.listen();
        this.layout();
        this.render();
        ss.start();
    }
    /** The page stops for good (control goes back). */
    stop() {
        const ss = this.ss;
        if (!ss)
            return;
        this.wentInactive();
        for (const f of this.unsubscribe.splice(0))
            f();
        ss.stop();
        this.controlSaid = "";
        this.displayShown = undefined;
        ss.picture.unmount();
        this.pictureInput?.cancel();
        this.pictureInput = null;
        this.keyInput?.detach();
        this.keyInput = null;
        this.ss = null;
        this.resize?.disconnect();
        this.resize = null;
        this.clipboardShown = false;
        this.loupe.stop();
        for (const f of this.off.splice(0))
            f();
    }
    /** What the session said changed. */
    changed(c) {
        switch (c) {
            case "status": {
                const ss = this.ss;
                if (ss.isMac !== this.wasMac) {
                    this.wasMac = ss.isMac;
                    this.relabel();
                }
                this.render();
                if (ss.status)
                    this.dispatchEvent(new CustomEvent("yoyo-status", { bubbles: true, composed: true, detail: ss.status }));
                if (this.takeWhenKnown && ss.status) {
                    this.takeWhenKnown = false;
                    this.takeControl();
                }
                break;
            }
            case "control":
                this.render();
                break;
            case "connection":
                this.renderConnection();
                break;
            case "audio":
                this.updateSoundButton();
                break;
            case "display":
                if (this.ss.displayId !== this.displayShown)
                    this.render();
                else
                    this.updateDisplayButton();
                break;
            case "clipboard":
                this.clipboardChanged();
                break;
            case "modifiers":
                this.updateModifierKeys();
                break;
            case "active":
                if (this.activeFlag)
                    this.becameActive();
                else
                    this.wentInactive();
                break;
        }
    }
    /** What happened, as the page says it (a toast, a haptic, the pill nudged, the keyboard). */
    noticed(n) {
        const w = this.words;
        switch (n.t) {
            case "took":
                this.vibrate(10);
                this.showCardOnce();
                break;
            case "tookOver":
                this.vibrate([20, 60, 20]);
                this.toast(w.t("tookOver", { name: ControlModel.displayName(n.name, w) }));
                break;
            case "noLongerControl":
                this.toast(w.t("noLongerControl"));
                break;
            case "elsewhere":
                this.toast(n.atComputer ? w.t("elsewhereAtComputer") : n.app ? w.t("elsewhereThrough", { app: n.app }) : w.t("elsewhere"));
                break;
            case "nudge":
                this.nudgePill();
                break;
            case "pairingOpen":
                // the window stays out of the remote picture: say so, or the click on "Pair iPhone" looks like nothing
                this.toast(w.t("pairingOpen"), 6000);
                break;
            case "editableFocused":
                if (this.sheet.hidden && !this.isKeyboardUp)
                    this.showKeyboard();
                break;
            case "permissionPrompted":
                this.toast(w.t("permissionPrompted"));
                break;
            case "failed":
                this.toast(errorText(n.error, w));
                break;
        }
    }
    becameActive() {
        if (this.wasActive)
            return;
        this.wasActive = true;
        this.updateStatsTimer();
        this.phoneHintAsked = false;
        void this.showPhoneHintIfNew();
        this.updateClipboardDot();
        // a page that starts with the picture alone (`immersive` set before it began): its chrome fades as it would
        // after going there
        this.showChrome();
    }
    wentInactive() {
        if (!this.wasActive)
            return;
        this.wasActive = false;
        this.hideHint();
        if (this.sndTimer)
            clearInterval(this.sndTimer);
        this.sndTimer = null;
        this.updateStatsTimer();
        this.trackpad.reset();
        this.pictureInput?.cancel();
    }
    /** The element's own listeners (once, as it is built). */
    wireEvents() {
        const st = this.stage;
        st.addEventListener("pointerdown", (e) => this.pointerDown(e));
        st.addEventListener("pointermove", (e) => this.pointerMove(e));
        st.addEventListener("pointerup", (e) => this.pointerUp(e, false));
        st.addEventListener("pointercancel", (e) => this.pointerUp(e, true));
        st.addEventListener("click", (e) => this.pictureInput?.click(e, this.inClip(e)));
        st.addEventListener("contextmenu", (e) => (this.pictureInput ? this.pictureInput.contextMenu(e, this.inClip(e)) : e.preventDefault()));
        st.addEventListener("wheel", (e) => void this.pictureInput?.wheel(e, this.inClip(e)), { passive: false });
        // (a touch on a button over the picture — full screen, a hint, Retry — is the button's: no default cancelled, so it
        // gets its click, and the picture / trackpad never sees it)
        st.addEventListener("touchstart", (e) => !this.onButton(e) && e.preventDefault(), { passive: false });
        const k = this.keys;
        k.addEventListener("focus", () => this.keyboardShown(true));
        k.addEventListener("blur", () => this.keyboardShown(false));
    }
    /** The page's listeners on the document and the window (while it runs). */
    listen() {
        const on = (t, type, fn, opts) => {
            t.addEventListener(type, fn, opts);
            this.off.push(() => t.removeEventListener(type, fn, opts));
        };
        on(document, "fullscreenchange", () => this.fullscreenChanged());
        on(document, "focusout", () => this.refocusKeys());
        on(window, "resize", () => this.queueLayout());
        const vv = window.visualViewport;
        if (vv) {
            on(vv, "resize", () => this.placeKeyBar());
            on(vv, "scroll", () => this.placeKeyBar());
        }
    }
    close() {
        this.dispatchEvent(new CustomEvent("yoyo-close", { bubbles: true, composed: true }));
        this._host.onClose?.();
    }
    // ---------------------------------------------------------------- control
    /** The pill's button (Take Control / Take Over: explicit, so another device's control too). In full screen: back to
     *  the page first, then the take. */
    takeControlTapped() {
        this.vibrate(8);
        if (this.fullScreen)
            this.setFullScreen(false);
        // a touch device controls with the trackpad and the keys: the picture alone has neither
        if (this.immersiveOn && this.mode !== "mouse")
            this.leaveImmersive("control");
        void this.ss?.takeControl();
    }
    /** The control pill's button (the explicit policy): the keyboard and any drag go, the screen goes back, and the
     *  page watches again — the same picture, nothing reopened. */
    stopControlTapped() {
        this.vibrate(8);
        this.keys.blur();
        this.trackpad.reset();
        this.ss?.releaseControl();
        this.showChrome();
    }
    /** Tells the session whether the page is view only now; into view only: the keyboard, the trackpad and the zoom go
     *  (the session gives control back), then the page as it is. */
    viewOnlyChanged() {
        const v = this.viewOnly;
        if (v) {
            this.keys.blur();
            this.trackpad.reset();
            this.ss?.picture.resetZoom();
        }
        if (this.ss)
            this.ss.viewOnly = v;
        this.updateFsButton();
        this.render();
        this.showChrome();
    }
    // ---------------------------------------------------------------- render
    render() {
        const ss = this.ss;
        if (!ss)
            return;
        const w = this.words;
        const showing = this.canShow;
        const controlling = this.controlling;
        this.clip.hidden = !showing;
        // the badge, or while this page doesn't control (and could) the pill with the button that takes it; a phone
        // turned to landscape is view only with no way back from here: the badge alone
        const agent = w.agentName ? w.t("badgeAgentNamed", { name: w.agentName }) : w.t("badgeAgent");
        const pill = controlPill(controlling, this.canControl && !this.layoutBox.phoneLandscape, ss.role);
        this.vpill.hidden = !pill;
        if (pill) {
            const [icon, label, title] = pill.t === "other"
                ? [ICONS.device, w.t("isControlling", { name: ControlModel.displayName(pill.name, w) }), w.t("takeOver")]
                : pill.t === "agent"
                    ? [ICONS.sparkle, agent, w.t("takeOver")]
                    : [ICONS.eye, w.t("badgeViewOnly"), w.t("takeControl")];
            this.vpill.classList.toggle("free", pill.t === "free");
            this.vpill.classList.toggle("agent", pill.t === "agent");
            this.vpill.classList.toggle("other", pill.t === "other");
            const iconBox = this.vpill.querySelector(".icon");
            if (iconBox.innerHTML !== icon)
                iconBox.innerHTML = icon;
            this.vpill.querySelector(".name").textContent = label;
            this.vpill.querySelector("button").textContent = title;
        }
        // in control under the explicit policy: the pill says so, with the button that gives the screen back
        const mine = showing && controlling && this.explicit;
        this.cpill.hidden = !mine;
        if (mine) {
            this.cpill.querySelector(".name").textContent = w.t("badgeYou");
            this.cpill.querySelector("button").textContent = w.t("stopControl");
        }
        const c = ss.role.t === "other" ? "none" : (this.status?.controller ?? "none");
        this.badge.hidden = !showing || !!pill || mine;
        this.badge.className = `badge glass ${c === "agent" ? "agent" : c === "user" ? "user" : "none"}`;
        const [icon, text] = c === "agent" ? [ICONS.sparkle, agent] : c === "user" ? [ICONS.handTap, w.t("badgeYou")] : [ICONS.eye, w.t("badgeViewOnly")];
        this.badge.innerHTML = `${icon}<span></span>`;
        this.badge.querySelector("span").textContent = text;
        // the pad's hint: watching (the page opens so), what takes the screen
        // (not under the explicit policy: a touch takes nothing there, the pill's button does)
        const watching = !controlling && this.canTake && !this.explicit ? this.status?.controller : undefined;
        const watchHint = watching === "agent" ? "agentTouchToTakeOver" : watching === "none" ? "touchToControl" : null;
        // until the pad was used once: what it is (people tap the picture and think the input is broken)
        const padNew = controlling && this.mode === "trackpad" && this.pref("PadUsed") !== "1";
        const padText = watchHint ?? (padNew ? "padHere" : null);
        this.padHint.innerHTML = padText ? `${ICONS.trackpad}<span></span>` : "";
        if (padText)
            this.padHint.querySelector("span").textContent = w.t(padText);
        if (!controlling) {
            // (the session let go of what was on its way: queued input, the sticky modifiers)
            if (this.trackpad.drag.isPressed)
                this.trackpad.reset();
            this.pictureInput?.cancel();
            // (watching with a mouse and keyboard, the keys stay where typing goes: a key takes the screen; a soft keyboard
            // brought up by its button stays while the take is on its way)
            if (this.isKeyboardUp && !ss.taking && (this.mode !== "mouse" || !this.canTake))
                this.keys.blur();
        }
        // in control, or watching with nobody else's control in the way (the keyboard takes the screen then)
        this.buttons.keyboard.disabled = !controlling && !this.canTake;
        this.fsButton.disabled = !showing && !this.viewOnly;
        // the permission note
        this.note.hidden = !(showing && this.status?.accessibility === false);
        if (!this.note.hidden) {
            this.note.innerHTML = `<span></span>`;
            this.note.querySelector("span").textContent = w.t("accessibilityNote");
            const b = el("button", "prominent small");
            b.textContent = w.t("requestPermissions");
            b.addEventListener("click", () => this.requestPermissions());
            this.note.append(b);
        }
        this.renderEmpty();
        this.updateDisplayButton();
        this.updateChrome();
        this.renderConnection();
        this.updateLoupe();
        this.updatePointerBadge();
        this.displayShown = ss.displayId;
        const said = `${this.status?.controller ?? "none"}|${controlling}`;
        if (said !== this.controlSaid) {
            this.controlSaid = said;
            this.dispatchEvent(new CustomEvent("yoyo-control", { bubbles: true, composed: true, detail: { controller: this.status?.controller ?? "none", mine: controlling } }));
        }
        if ((controlling || this.canTake) && !coarse())
            this.refocusKeys(true);
    }
    /** What shows instead of the picture: loading, unreachable, unavailable, the Screen Recording permission. */
    renderEmpty() {
        const w = this.words;
        const e = this.empty;
        if (this.canShow) {
            e.hidden = true;
            return;
        }
        e.hidden = false;
        e.innerHTML = "";
        const s = this.status;
        const parts = s
            ? !s.available
                ? s.unavailableAction
                    ? { icon: "warning", title: s.unavailableAction.headline ?? w.c("unavailable"), detail: s.unavailableAction.message ?? s.reason ?? w.c("unavailableDetail"), button: { text: s.unavailableAction.title, run: () => window.open(s.unavailableAction.url, "_blank", "noopener") } }
                    : { icon: "warning", title: w.c("unavailable"), detail: s.reason ?? w.c("unavailableDetail") }
                : { icon: "record", title: w.t("recordingNeeded"), detail: w.t("recordingNeededDetail"), button: { text: w.t("requestPermissions"), run: () => this.requestPermissions() } }
            : this.statusError
                ? { icon: "wifiOff", title: w.t("couldNotReach"), detail: errorText(this.statusError, w), button: { text: w.t("retry"), run: () => void this.refreshStatus(), quiet: true } }
                : { icon: null, title: "" };
        if (!parts.icon) {
            e.innerHTML = `<div class="spin"></div>`;
            return;
        }
        e.innerHTML = ICONS[parts.icon];
        const t = el("div", "title");
        t.textContent = parts.title;
        e.append(t);
        if (parts.detail) {
            const d = el("div", "detail");
            d.textContent = parts.detail;
            e.append(d);
        }
        if (parts.button) {
            const b = el("button", parts.button.quiet ? "round glass" : "prominent");
            b.textContent = parts.button.text;
            b.addEventListener("click", parts.button.run);
            e.append(b);
        }
    }
    async requestPermissions() {
        await this.ss?.requestPermissions();
    }
    renderConnection() {
        const s = this.ss;
        if (!s)
            return;
        const phase = s.phase();
        const showing = this.canShow;
        const live = phase.t === "live";
        const overlay = showing && !live && (s.hasPicture || phase.t !== "reconnecting" || phase.reason !== null);
        this.dim.classList.toggle("on", showing && s.hasPicture && !live);
        this.loupe.dim = showing && s.hasPicture && !live ? 0.45 : 0;
        this.conn.hidden = !overlay;
        if (overlay) {
            const text = phaseText(phase, this.isMac ? "mac" : this.status?.platform === "windows" ? "windows" : "linux", this.words.screenStrings());
            this.conn.innerHTML = phase.t === "unavailable" ? "" : `<div class="spin"></div>`;
            const t = el("div", "title");
            t.textContent = text?.title ?? "";
            this.conn.append(t);
            if (text?.detail) {
                const d = el("div", "detail");
                d.textContent = text.detail;
                this.conn.append(d);
            }
            if (phase.t === "unavailable") {
                const b = el("button", "prominent small");
                b.textContent = this.words.t("retry");
                b.addEventListener("click", () => s.retryConnection());
                this.conn.append(b);
            }
        }
        this.spinner.hidden = !(showing && !s.hasPicture && !overlay);
        if (!hasVideoDecoder() && showing && !this.conn.hidden)
            return;
        if (!hasVideoDecoder() && showing) {
            this.conn.hidden = false;
            this.spinner.hidden = true;
            this.conn.innerHTML = "";
            const t = el("div", "title");
            t.textContent = this.words.t("noVideo");
            this.conn.append(t);
        }
    }
    updateChrome() {
        const full = this.viewOnly;
        this.bar.hidden = full || this.alone;
        this.updateSoundBadge();
        const touchDevice = this.mode !== "mouse";
        this.buttons.close.hidden = !this._host.onClose && !this.hasAttribute("closable");
        this.bar.querySelector(".divider").hidden = this.buttons.close.hidden;
        this.buttons.mode.hidden = !touchDevice;
        this.buttons.keyboard.hidden = !touchDevice && !touchCapable();
        this.buttons.clipboard.hidden = !this.clipboardOn;
        this.buttons.sound.hidden = !this.ss?.hasAudio || !this.canShow;
        // (a phone turned to landscape is view only by itself: turning it back leaves; full screen locked it there, so its
        // button stays)
        this.fsButton.hidden = !this.canShow || (this.layoutBox.phoneLandscape && !this.fullScreen);
        // a mouse over the picture: the computer's pointer is the one that shows
        this.clip.style.cursor = this.mode === "mouse" && this.controlling && this.ss?.picture.drawsPointer ? "none" : "";
        if (full)
            this.hideHint();
        for (const k of this.clipKeys)
            k.hidden = !this.clipboardOn;
        this.queueLayout();
    }
    updateDisplayButton() {
        const n = this.status?.displays.length ?? 0;
        this.buttons.display.hidden = !(this.canShow && n > 1) || this.viewOnly;
    }
    // ---------------------------------------------------------------- layout
    queueLayout() {
        if (this.layoutQueued)
            return;
        this.layoutQueued = true;
        requestAnimationFrame(() => {
            this.layoutQueued = false;
            this.layout();
        });
    }
    /** Portrait: the picture at the top, the trackpad surface under it (the badges at its top), the buttons in a row at
     *  the bottom (the dock), also when wide. Full screen: the picture alone. */
    layout() {
        if (!this.built)
            return;
        const W = this.clientWidth, H = this.clientHeight;
        if (!(W > 0) || !(H > 0))
            return;
        this.hostRect = this.getBoundingClientRect();
        const cs = getComputedStyle(this.probe);
        const safe = { top: parseFloat(cs.paddingTop) || 0, right: parseFloat(cs.paddingRight) || 0, bottom: parseFloat(cs.paddingBottom) || 0, left: parseFloat(cs.paddingLeft) || 0 };
        const wide = W > H;
        const phoneLandscape = this.mode !== "mouse" && wide && H < 520;
        const wasViewOnly = this.viewOnly;
        this.layoutBox.wide = wide;
        this.layoutBox.phoneLandscape = phoneLandscape;
        if (this.viewOnly !== wasViewOnly)
            this.viewOnlyChanged();
        const full = this.viewOnly;
        const area = { x: safe.left, y: safe.top, width: W - safe.left - safe.right, height: H - safe.top - safe.bottom };
        // the dock: at the bottom, in the middle, under the picture / the trackpad (never over the computer's own dock);
        // full screen on a desktop: the picture alone
        const size = 52;
        this.bar.hidden = full || this.alone;
        if (!this.bar.hidden) {
            const top = H - safe.bottom - 10 - size;
            Object.assign(this.bar.style, { left: `${safe.left + (W - safe.left - safe.right) / 2}px`, top: `${top}px` });
            area.height = top - 10 - safe.top;
        }
        const aspect = this.imageSize.width > 0 && this.imageSize.height > 0 ? this.imageSize.width / this.imageSize.height : this.displayAspect();
        const badgeH = this.badges.offsetHeight || 34;
        const wantsPad = this.mode === "trackpad" && !full && !this.alone;
        const { picture, pad } = pageLayout(area, aspect, wantsPad ? badgeH + 16 : 0, wantsPad);
        this.layoutBox.picture = picture;
        this.layoutBox.pad = pad;
        place(this.clip, picture);
        this.pad.hidden = !pad;
        if (pad)
            place(this.pad, pad);
        this.padHint.style.marginTop = `${badgeH + 16}px`;
        // the session's picture fills the clip (laid out now: a host reads `pictureRect` right after a change)
        this.ss?.picture.layout();
        // the badges at the top of the surface, else of the picture
        const anchor = pad ?? picture;
        this.badges.style.left = `${anchor.x + anchor.width / 2}px`;
        this.badges.style.top = `${anchor.y + 8}px`;
        const mid = { x: picture.x + picture.width / 2, y: picture.y + picture.height / 2 };
        for (const e of [this.conn, this.spinner]) {
            e.style.left = `${mid.x}px`;
            e.style.top = `${mid.y}px`;
        }
        this.hintPill.style.left = `${mid.x}px`;
        this.hintPill.style.top = `${picture.y + 10}px`;
        this.zoomHint.style.left = `${mid.x}px`;
        this.zoomHint.style.top = `${picture.y + picture.height - 12 - 36}px`;
        this.stats.style.left = `${picture.x + 8}px`;
        this.stats.style.top = `${picture.y + 8}px`;
        const fsW = this.fsButton.offsetWidth || 36;
        this.fsButton.style.left = `${Math.max(picture.x + 8, picture.x + picture.width - 8 - fsW)}px`;
        this.fsButton.style.top = `${picture.y + picture.height - 8 - 36}px`;
        Object.assign(this.note.style, { left: `${safe.left + 12}px`, right: `${safe.right + 12}px`, top: "auto", bottom: `${H - (this.bar.hidden ? H - safe.bottom : parseFloat(this.bar.style.top || "0")) + 12}px` });
        this.toastEl.style.bottom = `${(this.bar.hidden ? safe.bottom : H - parseFloat(this.bar.style.top || `${H}`)) + 16}px`;
        this.placeKeyBar();
    }
    displayAspect() {
        const d = this.currentDisplay;
        return d && d.width > 0 && d.height > 0 ? d.width / d.height : 1.6;
    }
    get imageSize() {
        return this.ss?.picture.size ?? { width: 0, height: 0 };
    }
    /** The picture as it shows now (zoomed: bigger than its frame), in the clip's coordinates. */
    get shown() {
        return this.ss?.picture.shown ?? { x: 0, y: 0, width: 0, height: 0 };
    }
    get clipboardOn() {
        return this.ss?.clipboardOn ?? false;
    }
    // ---------------------------------------------------------------- pictures and the pointer
    /** The picture's size changed (the session's picture laid itself out again): the page around it too. */
    pictureArrived() {
        const { width: w, height: h } = this.imageSize;
        this.layout();
        this.dispatchEvent(new CustomEvent("yoyo-picture", { bubbles: true, composed: true, detail: { width: w, height: h } }));
        if (this.ss)
            this.loupe.setSource(this.ss.picture.canvas);
        this.renderConnection();
        this.spinner.hidden = true;
    }
    drawnPointer() {
        return this.ss?.picture.drawnPointer() ?? null;
    }
    displaySize() {
        return this.ss?.picture.displaySize() ?? { width: 0, height: 0 };
    }
    /** A click shows at once where it lands: a ring spreads (Reduce Motion: it only fades). */
    showClick(p) {
        const f = this.shown;
        if (!(f.width > 0))
            return;
        const r = el("div", "ring");
        r.style.left = `${f.x + p.x * f.width}px`;
        r.style.top = `${f.y + p.y * f.height}px`;
        if (reducedMotion())
            r.style.animationName = "none";
        this.overlay.append(r);
        setTimeout(() => r.remove(), reducedMotion() ? 150 : 260);
        this.ss?.picture.pulsePointer();
    }
    // ---------------------------------------------------------------- the loupe and the pointer badge
    updateLoupe() {
        if (!this.built)
            return;
        this.loupe.reduceMotion = reducedMotion();
        this.loupe.plain = reducedTransparency();
        const colors = this.loupeColors();
        this.loupe.accent = colors.accent;
        this.loupe.ink = colors.ink;
        const f = this.shown;
        const t = this.trackpad;
        if (!this.controlling || this.mode !== "trackpad" || !(f.width > 0) || !this.ss?.hasPicture) {
            if (this.loupe.visible)
                this.loupe.setVisible(false, false);
            return;
        }
        if (t.drag.isPressed || t.multiFinger) {
            if (this.loupe.visible)
                this.loupe.setVisible(false, true);
            return;
        }
        if (!t.fingersDown && !this.loupe.visible)
            return;
        const display = this.displaySize();
        const m = Loupe.magnification(display.width > 0 ? f.width / display.width : 1);
        const p = this.drawnPointer() ?? t.pointer;
        const clip = { x: 0, y: 0, width: this.layoutBox.picture.width, height: this.layoutBox.picture.height };
        this.loupe.aim({ x: f.x + p.x * f.width, y: f.y + p.y * f.height }, f, clip, m, Drop.radius({ width: clip.width, height: clip.height }));
        this.loupe.tinted = t.holdIsArmed;
        if (t.fingersDown && !this.loupe.visible) {
            this.loupe.setSource(this.ss.picture.canvas);
            this.loupe.setVisible(true, true);
        }
        else if (!t.fingersDown && this.loupe.visible)
            this.loupe.setVisible(false, true);
    }
    colorCache = null;
    loupeColors() {
        const cs = getComputedStyle(this);
        const a = cs.getPropertyValue("--yoyo-accent").trim(), i = cs.getPropertyValue("--yoyo-text").trim();
        const key = a + i;
        if (this.colorCache?.key === key)
            return this.colorCache;
        const rgb = (c) => {
            const m = /^#([0-9a-f]{6})$/i.exec(c);
            if (!m)
                return [0.85, 0.47, 0.34];
            const n = parseInt(m[1], 16);
            return [((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255];
        };
        this.colorCache = { accent: rgb(a), ink: rgb(i), key };
        return this.colorCache;
    }
    badgeKind = null;
    updatePointerBadge(lean = null) {
        const t = this.trackpad;
        const kind = !this.controlling ? null : t.drag.isPressed ? "drag" : t.isScrolling ? (this.scrollAxis ?? "undecided") : null;
        const f = this.shown;
        const p = this.drawnPointer() ?? t.pointer;
        if (!kind || !(f.width > 0)) {
            this.pbadge.hidden = true;
            this.badgeKind = null;
            return;
        }
        if (kind !== this.badgeKind) {
            this.badgeKind = kind;
            this.pbadge.innerHTML = ICONS[kind === "drag" ? "drag" : kind === "horizontal" ? "scrollH" : kind === "vertical" ? "scroll" : "drag"];
        }
        this.pbadge.style.transform = `translate3d(${f.x + p.x * f.width + 20}px, ${f.y + p.y * f.height + 24}px, 0)`;
        this.pbadge.hidden = false;
        const icon = this.pbadge.firstElementChild;
        if (lean && icon && !reducedMotion()) {
            const n = Math.hypot(lean.x, lean.y);
            if (n > 0)
                icon.style.translate = `${(lean.x / n) * 2.5}px ${(lean.y / n) * 2.5}px`;
            clearTimeout(this.leanTimer ?? undefined);
            this.leanTimer = setTimeout(() => icon && (icon.style.translate = ""), 120);
        }
    }
    leanTimer = null;
    scrollAxis = null;
    // ---------------------------------------------------------------- the trackpad's host
    trackpadHost() {
        const self = this;
        return {
            get controlling() {
                return self.controlling;
            },
            padRect: () => this.layoutBox.pad,
            shownPicture: () => ({ width: this.shown.width, height: this.shown.height }),
            display: () => this.displaySize(),
            drawnPointer: () => this.drawnPointer(),
            moveCursor: (p) => this.moveCursor(p),
            click: (kind, p) => this.ss?.click(kind, p),
            scroll: (step, p) => this.ss?.scroll(step, p),
            drag: (step) => this.ss?.drag(step),
            pointerMoved: (p) => this.ss?.move(p),
            touches: (down) => this.touches(down),
            quietTap: () => this.vibrate(4),
            tapFeedback: (p) => {
                this.showClick(p);
                this.vibrate(6);
            },
            threeFingerTap: () => this.toggleStats(),
            leftPad: (out) => this.pad.classList.toggle("outside", out),
            holdArmed: () => this.updateLoupe(),
            pressed: (on) => {
                const pic = this.ss?.picture;
                pic?.setPointerPressed(on);
                pic?.holdPointer("drag", on);
                if (on && pic && !pic.pointerShown)
                    this.showClick(this.trackpad.pointer);
                this.updatePointerBadge();
            },
            scrolling: (axis, lean) => {
                this.scrollAxis = axis || null;
                this.updatePointerBadge(lean);
            },
            loupeChanged: () => this.updateLoupe(),
            gestureBegan: () => this.updateLoupe(),
            vibrate: (p) => this.vibrate(p),
        };
    }
    /** The pointer goes to `p` at once: this page sent it there. */
    moveCursor(p) {
        this.trackpad.pointer = p;
        this.ss?.picture.moveLocalPointer(p);
    }
    /** The first finger came down on the trackpad / picture, or the last one lifted: the session's (a touch takes the
     *  screen when it may; `deferTake`: a touch on the picture in touch mode, which may be a pinch), and the page's own —
     *  the hint goes, a soft keyboard goes at a touch. */
    touches(down, deferTake = false) {
        const ss = this.ss;
        if (!ss)
            return;
        if (down) {
            this.hideHint();
            if (this.isKeyboardUp && this.mode !== "mouse") {
                this.trackpad.quieten();
                this.keys.blur();
            }
        }
        ss.fingers(down, deferTake);
    }
    nudgePill() {
        this.vibrate(5);
        // (faded with the rest in full screen / the picture alone)
        this.showChrome();
        if (reducedMotion())
            return;
        this.vpill.classList.remove("nudge");
        void this.vpill.offsetWidth;
        this.vpill.classList.add("nudge");
    }
    // ---------------------------------------------------------------- pointer events
    local(e) {
        const r = this.hostRect ?? this.getBoundingClientRect();
        return { x: e.clientX - r.left, y: e.clientY - r.top };
    }
    /** An event's point in the clip (the picture's box: what `PictureInput` reads). */
    inClip(e) {
        const p = this.local(e);
        const r = this.layoutBox.picture;
        return { x: p.x - r.x, y: p.y - r.y };
    }
    /** The event started on a button in the stage (not the picture's). */
    onButton(e) {
        for (const n of e.composedPath()) {
            if (n === this.stage)
                return false;
            if (n instanceof HTMLButtonElement)
                return true;
        }
        return false;
    }
    /** A pointer on the stage: a finger on the trackpad is the trackpad's; on the picture (a finger, a mouse) the
     *  picture's input (`PictureInput`). */
    pointerDown(e) {
        const pi = this.pictureInput;
        if (!this.ss || !pi || this.onButton(e))
            return;
        this.hostRect = this.getBoundingClientRect();
        const p = this.local(e);
        if ((e.pointerType === "touch" || (e.pointerType === "pen" && this.mode !== "mouse")) && this.mode === "trackpad") {
            if (this.trackpad.down(e.pointerId, p, e.timeStamp / 1000)) {
                e.preventDefault();
                this.padPointers.add(e.pointerId);
                if (this.pref("PadUsed") !== "1") {
                    // found the pad: its hint goes
                    this.setPref("PadUsed", "1");
                    this.render();
                }
                this.stage.setPointerCapture(e.pointerId);
                return;
            }
        }
        if (pi.down(e, this.inClip(e)))
            this.stage.setPointerCapture(e.pointerId);
    }
    pointerMove(e) {
        if (this.padPointers.has(e.pointerId)) {
            const samples = (e.getCoalescedEvents?.() ?? []).map((c) => ({ p: this.local(c), t: c.timeStamp / 1000 }));
            this.trackpad.move(e.pointerId, this.local(e), samples, e.timeStamp / 1000);
            return;
        }
        this.pictureInput?.move(e, this.inClip(e));
    }
    pointerUp(e, cancelled) {
        if (this.padPointers.delete(e.pointerId)) {
            this.trackpad.up(e.pointerId, this.local(e), cancelled, e.timeStamp / 1000);
            return;
        }
        this.pictureInput?.up(e, this.inClip(e), cancelled);
    }
    /** A tap on the picture that isn't input: in view only the chrome shows; else it says what a tap does here. */
    pictureTapped() {
        if (this.viewOnly) {
            this.showChrome();
            return;
        }
        this.vibrate(4);
        // in trackpad mode a tap on the picture doesn't click: say where clicks go
        if (this.mode === "trackpad" && this.controlling) {
            this.showZoomHint(this.words.t("tapUsesPad"), "trackpad");
            return;
        }
        const z = this.ss?.picture.zoom.zoomed ?? false;
        this.showZoomHint(this.words.t(z ? "doubleTapToFit" : "pinchToZoom"), z ? "exitFull" : "zoomIn");
    }
    showZoomHint(text, icon) {
        this.zoomHint.innerHTML = `${ICONS[icon]}<span></span>`;
        this.zoomHint.querySelector("span").textContent = text;
        this.zoomHint.classList.add("shown");
        if (this.zoomHintHide)
            clearTimeout(this.zoomHintHide);
        this.zoomHintHide = setTimeout(() => this.hideZoomHint(), 1600);
    }
    zoomHintHide = null;
    hideZoomHint() {
        this.zoomHint.classList.remove("shown");
    }
    handleError(e) {
        try {
            return this._host.handleError?.(e) === true;
        }
        catch {
            return false;
        }
    }
    // ---------------------------------------------------------------- keyboard
    get isKeyboardUp() {
        return this.root.activeElement === this.keys;
    }
    /** With a mouse and keyboard, typing goes to the hidden field: it keeps the focus. On a device with a touch screen
     *  too, only a mouse press focuses it (else its soft keyboard would come back each time it is put away). */
    refocusKeys(now = false, mousePress = false) {
        if (this.bareOn)
            return;
        if (this.mode !== "mouse" || !(this.controlling || this.canTake) || !this.activeFlag)
            return;
        if (!mousePress && touchCapable())
            return;
        const go = () => {
            const a = document.activeElement;
            if (this.sheet.hidden && this.menu.hidden && (!a || a === document.body || a === this)) {
                // (where typing goes with a mouse and keyboard: a touch screen's soft keyboard stays away)
                this.keys.setAttribute("inputmode", "none");
                this.keys.focus({ preventScroll: true });
            }
        };
        if (now)
            go();
        else
            setTimeout(go, 0);
    }
    /** The keyboard button: up (taking the screen when watching: typing is input; the keyboard comes up at once, as the
     *  tap allows, and what is typed meanwhile waits for the take) or away. */
    toggleKeyboard() {
        if (this.isKeyboardUp && !this.keys.hasAttribute("inputmode"))
            this.keys.blur();
        else if (this.controlling || this.canTake) {
            this.ss?.requestInput();
            this.showKeyboard();
        }
    }
    showKeyboard() {
        resetField(this.keys);
        // (focused for a hardware keyboard: focused again without inputmode none, so the soft keyboard comes)
        if (this.isKeyboardUp)
            this.keys.blur();
        this.keys.removeAttribute("inputmode");
        this.keys.focus({ preventScroll: true });
        // (a window without focus sends no focus event)
        this.keyboardShown(this.isKeyboardUp);
        // a browser that only shows the keyboard from a tap (iOS Safari): a hint to tap
        if (!this.isKeyboardUp)
            this.showHintText(this.words.t("tapToType"), "keyboard", () => this.keys.focus({ preventScroll: true }));
    }
    keyboardShown(on) {
        // (the hidden field focused for a hardware keyboard, inputmode none: no soft keyboard, so neither key bar nor "on")
        const soft = on && !this.keys.hasAttribute("inputmode");
        this.keybar.hidden = !soft;
        this.buttons.keyboard.classList.toggle("on", soft);
        this.placeKeyBar();
    }
    /** The key bar sits on top of the soft keyboard (the visual viewport's bottom). */
    placeKeyBar() {
        if (this.keybar.hidden)
            return;
        const vv = window.visualViewport;
        const bottom = vv ? vv.offsetTop + vv.height : window.innerHeight;
        this.keybar.style.top = `${bottom - this.keybar.offsetHeight}px`;
    }
    buildKeyBar() {
        const kb = this.keybar;
        const key = (label, cls, run, holdMenu) => {
            const b = el("button", cls, label);
            b.type = "button";
            let held = null;
            let longPressed = false;
            // never take the focus from the text field (the keyboard stays up)
            b.addEventListener("pointerdown", (e) => {
                e.preventDefault();
                longPressed = false;
                if (holdMenu)
                    held = setTimeout(() => {
                        longPressed = true;
                        this.vibrate(8);
                        holdMenu(b);
                    }, KEY_HOLD_MS);
            });
            const cancel = () => {
                if (held)
                    clearTimeout(held);
                held = null;
            };
            b.addEventListener("pointerup", cancel);
            b.addEventListener("pointercancel", cancel);
            b.addEventListener("pointerleave", cancel);
            b.addEventListener("contextmenu", (e) => e.preventDefault());
            b.addEventListener("click", (e) => {
                e.preventDefault();
                if (longPressed)
                    return;
                this.vibrate(3);
                run();
            });
            kb.append(b);
            return b;
        };
        for (const [m, glyph] of [["cmd", "⌘"], ["shift", "⇧"], ["alt", "⌥"], ["ctrl", "⌃"]]) {
            this.keybarButtons.set(m, key(glyph, "", () => this.toggleModifier(m)));
        }
        kb.append(el("span", "gap"));
        for (const [glyph, name] of [["esc", "escape"], ["tab", "tab"], ["←", "left"], ["↑", "up"], ["↓", "down"], ["→", "right"]]) {
            const b = key(glyph, glyph.length > 1 ? "word" : "", () => this.sendKey(name));
            b.dataset.key = name;
        }
        kb.append(el("span", "gap"));
        const paste = key("", "word", () => void this.pasteOnMac(), (b) => {
            if (this._backend?.sendsClipboardFiles)
                this.openPickMenu(b);
        });
        paste.dataset.clip = "paste";
        const copy = key("", "word", () => void this.copyFromMac());
        copy.dataset.clip = "copy";
        this.clipKeys = [paste, copy];
        kb.append(el("span", "gap"));
        const hide = key(ICONS.keyboardDown, "", () => this.keys.blur());
        hide.dataset.key = "hide";
    }
    relabelKeyBar() {
        const w = this.words;
        const names = { cmd: "commandKey", shift: "shiftKey", alt: "optionKey", ctrl: "controlKey" };
        for (const [m, b] of this.keybarButtons)
            b.setAttribute("aria-label", w.t(names[m]));
        const keyNames = { escape: "escape", tab: "tab", left: "leftArrow", up: "upArrow", down: "downArrow", right: "rightArrow", hide: "hideKeyboard" };
        for (const b of this.keybar.querySelectorAll("button[data-key]"))
            b.setAttribute("aria-label", w.t(keyNames[b.dataset.key]));
        const [paste, copy] = this.clipKeys;
        if (paste) {
            paste.innerHTML = `${ICONS.paste}<span></span>`;
            paste.querySelector("span").textContent = w.c("pasteOn");
            paste.title = this._backend?.sendsClipboardFiles ? w.t("holdForFiles") : "";
        }
        if (copy) {
            copy.innerHTML = `${ICONS.copyFrom}<span></span>`;
            copy.querySelector("span").textContent = w.c("copyFrom");
        }
    }
    toggleModifier(m) {
        this.ss?.toggleModifier(m);
    }
    updateModifierKeys() {
        const on = this.ss?.modifiers ?? new Set();
        for (const [m, b] of this.keybarButtons) {
            b.classList.toggle("on", on.has(m));
            b.setAttribute("aria-pressed", String(on.has(m)));
        }
    }
    sendKey(name) {
        this.ss?.key(name);
    }
    // ---------------------------------------------------------------- modes, the card, full screen, sound
    switchMode() {
        if (this.mode === "mouse")
            return;
        this.trackpad.reset();
        this.pictureInput?.cancel();
        this.mode = this.mode === "trackpad" ? "touch" : "trackpad";
        this.setPref("TouchMode", this.mode);
        this.vibrate(8);
        this.ss?.picture.resetZoom();
        this.updateModeButton();
        this.layout();
        this.render();
        if (this.controlling)
            this.showCardOnce();
    }
    updateModeButton() {
        const b = this.buttons.mode;
        const touchNow = this.mode === "touch";
        this.setIcon(b, touchNow ? "touch" : "trackpad");
        const label = this.words.t(touchNow ? "switchToTrackpad" : "switchToTouch");
        b.setAttribute("aria-label", label);
        b.title = label;
    }
    showCardOnce() {
        if (this.mode === "mouse")
            return;
        const key = this.mode === "trackpad" ? "GestureCard2Shown" : "TouchCardShown";
        const hints = new GestureHints(this.pref(key) === "1");
        if (!hints.take())
            return;
        this.setPref(key, "1");
        this.openCard();
    }
    openCard() {
        const w = this.words;
        const rows = this.mode === "trackpad"
            ? [
                ["pointer", "dragOneFinger", "movePointer"],
                ["handTap", "tap", "click"],
                ["doubleTap", "doubleTap", "doubleClick"],
                ["twoFingers", "tapTwoFingers", "rightClick"],
                ["select", "holdThenDrag", "selectOrDrag"],
                ["drag", "dragThreeFingers", "dragKeepGoing"],
                ["scroll", "dragTwoFingers", "scroll"],
            ]
            : this.mode === "touch"
                ? [
                    ["handTap", "tap", "click"],
                    ["doubleTap", "doubleTap", "doubleClick"],
                    ["hold", "touchAndHold", "rightClick"],
                    ["scroll", "dragOneFinger", "scroll"],
                    ["pinch", "pinch", "zoomPicture"],
                ]
                : [
                    ["mouse", "clickMouse", "clickMouseAction"],
                    ["drag", "dragMouse", "selectOrDrag"],
                    ["scroll", "wheel", "scroll"],
                    ["key", "typeKeys", "typeKeysAction"],
                ];
        const title = this.mode === "trackpad" ? "trackpadGestures" : this.mode === "touch" ? "touchGestures" : "mouseGestures";
        const intro = this.mode === "trackpad" ? "trackpadIntro" : this.mode === "touch" ? "touchIntro" : "mouseIntro";
        const card = el("div", "card");
        const h = el("h2");
        h.textContent = w.t(title);
        const p = el("p", "intro");
        p.textContent = w.t(intro);
        const table = el("table");
        const head = el("tr");
        head.innerHTML = `<th></th><th></th><th></th>`;
        head.children[1].textContent = w.t("gesture");
        head.children[2].textContent = w.t("action");
        table.append(head);
        const addRow = (icon, g, a) => {
            const tr = el("tr");
            tr.innerHTML = `<td class="icon">${ICONS[icon]}</td><td></td><td class="what"></td>`;
            tr.children[1].textContent = g;
            tr.children[2].textContent = a;
            table.append(tr);
        };
        for (const [i, g, a] of rows)
            addRow(i, w.t(g), w.t(a));
        card.append(h, p, table);
        if (this.clipboardOn) {
            const h3 = el("h3");
            h3.textContent = w.t("clipboard");
            const t2 = el("table");
            const add2 = (icon, g, a) => {
                const tr = el("tr");
                tr.innerHTML = `<td class="icon">${ICONS[icon]}</td><td></td><td class="what"></td>`;
                tr.children[1].textContent = g;
                tr.children[2].textContent = a;
                t2.append(tr);
            };
            add2("paste", w.c("pasteOn"), w.c("pasteExplained"));
            add2("copyFrom", w.c("copyFrom"), w.c("copyExplained"));
            card.append(h3, t2);
            if (this._backend?.sendsClipboardFiles) {
                const foot = el("p", "foot");
                foot.textContent = w.t("sendFilesHint");
                card.append(foot);
            }
        }
        const done = el("button", "prominent done");
        done.textContent = w.t("gotIt");
        done.addEventListener("click", () => this.closeOverlays());
        card.append(done);
        this.openSheet(card);
    }
    toggleFullScreen() {
        // the host's picture alone: its button is the way out
        if (this.immersiveOn) {
            this.leaveImmersive("exit");
            return;
        }
        if (this.mode === "mouse") {
            if (document.fullscreenElement === this)
                void document.exitFullscreen?.().catch(() => { });
            else if (this.desktopFull)
                this.setDesktopFull(false);
            else {
                // a browser without element full screen (or refusing it): the element fills the page instead
                const asked = this.requestFullscreen?.({ navigationUI: "hide" });
                if (!asked)
                    this.setDesktopFull(true);
                else
                    asked.catch(() => this.setDesktopFull(true));
            }
            return;
        }
        this.setFullScreen(!this.fullScreen);
    }
    /** Full screen on a touch device: the picture alone, view only (control given back), landscape where it can lock. */
    setFullScreen(on) {
        if (on === this.fullScreen)
            return;
        this.fullScreen = on;
        this.toggleAttribute("fullscreen", on);
        if (on) {
            void this.requestFullscreen?.({ navigationUI: "hide" })
                .then(() => screen.orientation.lock?.("landscape"))
                .catch(() => { });
        }
        else {
            screen.orientation?.unlock?.();
            if (document.fullscreenElement === this)
                void document.exitFullscreen().catch(() => { });
        }
        this.vibrate(8);
        this.viewOnlyChanged();
        this.layout();
    }
    /** The host's `immersive`: the picture alone in the element's box (no browser full screen asked). */
    setImmersive(on) {
        if (on === this.immersiveOn)
            return;
        this.immersiveOn = on;
        if (this.hasAttribute("immersive") !== on)
            this.toggleAttribute("immersive", on);
        if (!this.built)
            return;
        this.updateFsButton();
        if (!this.ss)
            return;
        if (this.mode === "mouse") {
            this.render();
            this.layout();
            this.showChrome();
        }
        else {
            this.viewOnlyChanged();
            this.layout();
        }
    }
    /** The host's `bare`: the picture and nothing else, view only; off: the page as it is set, on the same stream. */
    setBare(on) {
        if (on === this.bareOn)
            return;
        this.bareOn = on;
        if (this.hasAttribute("bare") !== on)
            this.toggleAttribute("bare", on);
        if (!this.built)
            return;
        if (on) {
            this.takeWhenKnown = false;
            this.closeOverlays();
            this.hideHint();
            this.hideZoomHint();
        }
        if (this.ss) {
            this.ss.quiet = on;
            this.viewOnlyChanged();
            this.layout();
        }
        else
            this.updateFsButton();
    }
    /** The page leaves the host's picture alone by itself: its exit button, or (a touch device) into control. */
    leaveImmersive(by) {
        if (!this.immersiveOn)
            return;
        this.setImmersive(false);
        this.dispatchEvent(new CustomEvent("yoyo-immersive", { bubbles: true, composed: true, detail: { on: false, by } }));
    }
    /** Full screen with a mouse: the picture alone, still in control. */
    setDesktopFull(on) {
        this.desktopFull = on;
        this.toggleAttribute("fullscreen", on);
        this.updateFsButton();
        this.layout();
        this.showChrome();
    }
    fullscreenChanged() {
        const inFull = document.fullscreenElement === this;
        if (this.mode === "mouse") {
            this.setDesktopFull(inFull);
            return;
        }
        if (!inFull && this.fullScreen)
            this.setFullScreen(false);
    }
    updateFsButton() {
        if (!this.built)
            return;
        const on = this.immersiveOn || (this.mode === "mouse" ? this.desktopFull : this.fullScreen);
        const label = this.words.t(this.immersiveOn ? "exitImmersive" : on ? "exitFullScreen" : this.mode === "mouse" ? "fullScreenDesktop" : "fullScreen");
        // in full screen the way out says so
        this.setIcon(this.fsButton, on ? "exitFull" : "enterFull");
        this.fsButton.classList.toggle("labeled", on);
        if (on) {
            const t = el("span");
            t.textContent = label;
            this.fsButton.append(t);
        }
        this.fsButton.setAttribute("aria-label", label);
        this.fsButton.title = label;
        // (a phone turned to landscape is view only by itself: turning it back leaves; full screen locked it there, so its
        // button stays)
        this.fsButton.hidden = !this.canShow || (this.layoutBox.phoneLandscape && !this.fullScreen);
        // (the dock went or came with it: so does the speaker beside the pill)
        this.updateSoundBadge();
    }
    /** The full-screen button and the badges show; in view-only full screen they fade after a moment. */
    showChrome() {
        if (this.chromeFade)
            clearTimeout(this.chromeFade);
        this.chromeFade = null;
        this.fsButton.classList.remove("faded");
        this.badges.classList.remove("faded");
        if (!this.viewOnly && !this.alone)
            return;
        this.chromeFade = setTimeout(() => {
            this.fsButton.classList.add("faded");
            this.badges.classList.add("faded");
        }, CHROME_FADE_MS);
    }
    toggleSound() {
        const s = this.ss;
        if (!s)
            return;
        s.setAudioOn(!s.audioOn);
        this.vibrate(6);
    }
    updateSoundButton() {
        const s = this.ss;
        if (!this.built)
            return;
        const on = s?.audioOn ?? true;
        this.setIcon(this.buttons.sound, on ? "speaker" : "speakerOff");
        const label = this.words.c(on ? "soundMute" : "soundPlay");
        this.buttons.sound.setAttribute("aria-label", label);
        this.buttons.sound.title = label;
        this.buttons.sound.hidden = !s?.hasAudio || this.viewOnly || !this.canShow;
        this.updateSoundBadge();
    }
    /** The speaker beside the pill while the dock is away (`soundBadge`): heard now / quiet / muted; a tap is its switch.
     *  "Heard" follows the sound itself, so it is looked at four times a second while it shows. */
    updateSoundBadge() {
        if (!this.built)
            return;
        const s = this.ss;
        const state = this.bareOn ? null : soundBadge(this.viewOnly || this.alone, !!s?.hasAudio && this.canShow, s?.audioOn ?? true, s?.audioHeard ?? false);
        this.snd.hidden = !state;
        const watch = state === "heard" || state === "quiet";
        if (watch && !this.sndTimer)
            this.sndTimer = setInterval(() => this.updateSoundBadge(), 250);
        else if (!watch && this.sndTimer) {
            clearInterval(this.sndTimer);
            this.sndTimer = null;
        }
        if (!state)
            return;
        // the slider where the sound is on, at the volume kept (not under a finger that is moving it)
        this.vol.hidden = state === "muted";
        const at = String(Math.round((s?.audioVolume ?? 1) * 100));
        if (this.vol.value !== at && this.shadowRoot?.activeElement !== this.vol)
            this.vol.value = at;
        if (this.snd.dataset.state === state)
            return;
        this.snd.dataset.state = state;
        this.snd.className = `snd glass ${state}`;
        const tog = this.snd.querySelector(".tog");
        tog.querySelector(".icon").innerHTML = ICONS[state === "muted" ? "speakerOff" : "speaker"];
        tog.querySelector(".name").textContent = this.words.t(state === "heard" ? "soundHeard" : state === "quiet" ? "soundQuiet" : "soundMuted");
        const label = this.words.c(state === "muted" ? "soundPlay" : "soundMute");
        tog.setAttribute("aria-label", label);
        tog.title = label;
        this.vol.setAttribute("aria-label", this.words.t("soundVolume"));
        this.vol.title = this.words.t("soundVolume");
    }
    // ---------------------------------------------------------------- menus and sheets
    openMenu(anchor, sections) {
        const m = this.menu;
        m.innerHTML = "";
        for (const s of sections) {
            const sec = el("div", "section");
            if (s.title) {
                const t = el("div", "title");
                t.textContent = s.title;
                sec.append(t);
            }
            for (const it of s.items) {
                const b = el("button");
                b.type = "button";
                b.setAttribute("role", "menuitem");
                b.disabled = !!it.disabled;
                b.innerHTML = `<span class="mark">${it.checked ? ICONS.check : it.icon ? ICONS[it.icon] : ""}</span><span class="label"><span></span><span class="sub"></span></span>`;
                b.querySelector(".label > span").textContent = it.label;
                const sub = b.querySelector(".sub");
                if (it.sub)
                    sub.textContent = it.sub;
                else
                    sub.remove();
                b.addEventListener("click", () => {
                    this.closeOverlays();
                    it.run();
                });
                sec.append(b);
            }
            m.append(sec);
        }
        m.hidden = false;
        this.scrim.hidden = false;
        this.scrim.style.background = "transparent";
        const W = this.clientWidth, H = this.clientHeight;
        const r = anchor.getBoundingClientRect();
        const host = this.getBoundingClientRect();
        const mw = Math.min(m.offsetWidth, W - 24);
        const left = Math.min(Math.max(12, r.left - host.left + r.width / 2 - mw / 2), W - mw - 12);
        const above = r.top - host.top > H / 2;
        m.style.left = `${left}px`;
        m.style.top = above ? "auto" : `${r.bottom - host.top + 8}px`;
        m.style.bottom = above ? `${H - (r.top - host.top) + 8}px` : "auto";
        m.style.transformOrigin = above ? "bottom center" : "top center";
        requestAnimationFrame(() => {
            m.classList.add("shown");
            this.scrim.classList.add("shown");
        });
    }
    openSheet(content) {
        this.keys.blur();
        this.sheet.innerHTML = `<div class="grabber"></div>`;
        this.sheet.append(content);
        this.sheet.hidden = false;
        this.scrim.hidden = false;
        this.scrim.style.background = "";
        requestAnimationFrame(() => {
            this.sheet.classList.add("shown");
            this.scrim.classList.add("shown");
        });
    }
    closeOverlays() {
        for (const e of [this.menu, this.sheet, this.scrim])
            e.classList.remove("shown");
        const done = () => {
            for (const e of [this.menu, this.sheet, this.scrim])
                if (!e.classList.contains("shown"))
                    e.hidden = true;
            if (this.sheet.hidden)
                this.sheet.innerHTML = "";
            this.refocusKeys();
        };
        setTimeout(done, reducedMotion() ? 0 : 280);
    }
    /** The More menu: what the dock doesn't show (gestures, display, clipboard, sound, full screen). */
    openMoreMenu(anchor) {
        const w = this.words;
        const s = this.ss;
        const items = [];
        if (this.canShow && !this.fsButton.hidden) {
            const on = this.mode === "mouse" ? this.desktopFull : this.fullScreen;
            items.push({ label: w.t(on ? "exitFullScreen" : this.mode === "mouse" ? "fullScreenDesktop" : "fullScreen"), icon: on ? "exitFull" : "enterFull", run: () => this.toggleFullScreen() });
        }
        if (s?.hasAudio && this.canShow) {
            items.push({ label: w.c(s.audioOn ? "soundMute" : "soundPlay"), icon: s.audioOn ? "speakerOff" : "speaker", run: () => this.toggleSound() });
        }
        if (this.canShow && (this.status?.displays.length ?? 0) > 1)
            items.push({ label: w.t("display"), sub: this.currentDisplay ? displayTitle(this.currentDisplay, this.status.displays.indexOf(this.currentDisplay), w) : null, icon: "display", run: () => this.openDisplayMenu(anchor) });
        if (this.clipboardOn)
            items.push({ label: w.t("clipboard"), sub: this.buttons.clipboard.querySelector(".dot") ? w.t("newDot") : null, icon: "clipboard", run: () => this.openClipboardMenu(anchor) });
        if (this.mode !== "mouse")
            items.push({ label: w.t("gestures"), icon: "question", run: () => this.openCard() });
        if (!items.length)
            items.push({ label: w.t("nothingMore"), disabled: true, run: () => { } });
        this.openMenu(anchor, [{ items }]);
    }
    openDisplayMenu(anchor) {
        const s = this.status;
        if (!s)
            return;
        const w = this.words;
        const current = this.currentDisplay?.id;
        this.openMenu(anchor, [
            {
                title: w.t("display"),
                items: s.displays.map((d, i) => ({ label: displayTitle(d, i, w), sub: displaySubtitle(d, w), checked: d.id === current, run: () => this.selectDisplay(d.id) })),
            },
        ]);
    }
    selectDisplay(id) {
        this.ss?.selectDisplay(id);
    }
    // ---------------------------------------------------------------- clipboard
    /** The session's clipboard changed (it came or went, its state): the buttons, the hints, the dot. */
    clipboardChanged() {
        const ss = this.ss;
        if (!ss)
            return;
        if (ss.clipboardOn !== this.clipboardShown) {
            this.clipboardShown = ss.clipboardOn;
            this.updateChrome();
            this.layout();
        }
        const st = ss.clipboard;
        if (!st) {
            this.hideHint();
            this.updateClipboardDot();
            return;
        }
        const summary = st.status?.item ?? null;
        if (st.status) {
            if (this.activeFlag && !this.viewOnly) {
                const h = ClipboardHints.onMacChange(summary, this.macCountKnown, this.words);
                if (h)
                    this.showHint(h);
            }
            this.macCountKnown = summary?.changeCount ?? -1;
            this.marks.knowMac(summary);
        }
        void this.showPhoneHintIfNew();
        this.updateClipboardDot();
    }
    /** What this browser's clipboard holds, when it lets the page look without asking (Chrome with the permission granted). */
    async phoneClipboard() {
        try {
            const perm = await navigator.permissions?.query({ name: "clipboard-read" });
            if (perm?.state !== "granted" || !navigator.clipboard?.read)
                return { kind: null, count: null };
            const items = await navigator.clipboard.read();
            const types = items.flatMap((i) => [...i.types]);
            if (types.some((t) => t.startsWith("image/")))
                return { kind: "image", count: types.join(",") + items.length };
            const text = items.find((i) => i.types.includes("text/plain"));
            if (!text)
                return { kind: null, count: null };
            const s = await (await text.getType("text/plain")).text();
            if (!s.trim())
                return { kind: null, count: null };
            return { kind: /^https?:\/\/\S+$/.test(s.trim()) ? "link" : "text", count: `${s.length}:${s.slice(0, 64)}` };
        }
        catch {
            return { kind: null, count: null };
        }
    }
    async showPhoneHintIfNew() {
        if (this.phoneHintAsked || !this.clipboardOn || !this.activeFlag || this.viewOnly || this.ss?.clipboard?.status?.available === false)
            return;
        this.phoneHintAsked = true;
        const { kind, count } = await this.phoneClipboard();
        this.phoneCount = count;
        this.phoneKind = kind;
        const h = ClipboardHints.onAppear(this.marks, count, kind);
        if (h)
            this.showHint(h);
        this.updateClipboardDot();
    }
    phoneCount = null;
    phoneKind = null;
    updateClipboardDot() {
        if (!this.buttons)
            return;
        const on = this.clipboardOn && this.marks.dot(this.phoneCount, this.phoneKind, this.ss?.clipboard?.status?.item ?? null, this.words);
        for (const b of [this.buttons.clipboard, this.buttons.more]) {
            const dot = b.querySelector(".dot");
            if (on && !dot)
                b.append(el("span", "dot"));
            else if (!on)
                dot?.remove();
            b.setAttribute("aria-description", on ? this.words.t("newDot") : "");
        }
    }
    showHint(h) {
        const w = this.words;
        const item = this.ss?.clipboard?.status?.item;
        const text = h.t === "phone" ? ClipboardActions.phoneHint(h.kind, w) : item ? ClipboardActions.macHint(item, w) : null;
        if (!text)
            return;
        this.hint = h;
        this.showHintText(text, h.t === "phone" ? "paste" : "copyFrom", null);
    }
    hintAction = null;
    showHintText(text, icon, action) {
        this.hintAction = action;
        this.hintPill.innerHTML = `${ICONS[icon]}<span></span>`;
        this.hintPill.querySelector("span").textContent = text;
        this.hintPill.setAttribute("aria-label", text);
        this.hintPill.classList.add("shown");
        if (this.hintTimer)
            clearTimeout(this.hintTimer);
        this.hintTimer = setTimeout(() => this.hideHint(), HINT_DURATION_MS);
    }
    hideHint() {
        this.hint = null;
        this.hintAction = null;
        this.hintPill?.classList.remove("shown");
        if (this.hintTimer)
            clearTimeout(this.hintTimer);
        this.hintTimer = null;
    }
    hintTapped() {
        const h = this.hint, action = this.hintAction;
        this.hideHint();
        if (action)
            return action();
        if (h?.t === "phone")
            void this.pasteOnMac();
        else if (h?.t === "mac")
            void this.copyFromMac();
    }
    openClipboardMenu(anchor) {
        const w = this.words;
        const mac = this.ss?.clipboard?.status ?? null;
        this.marks.sawMenu(this.phoneCount, mac?.item ?? null);
        this.updateClipboardDot();
        this.hideHint();
        const paste = ClipboardActions.pasteItem(this.phoneKind, mac, w);
        const copy = ClipboardActions.copyItem(mac, w);
        const sendOk = !mac || mac.available;
        const files = this._backend?.sendsClipboardFiles
            ? [
                { label: w.t("photos"), icon: "photo", disabled: !sendOk, run: () => this.pick("photos") },
                { label: w.t("files"), icon: "folder", disabled: !sendOk, run: () => this.pick("files") },
            ]
            : [];
        this.openMenu(anchor, [
            { title: w.c("sendTo"), items: [{ label: w.c("pasteOn"), sub: paste.subtitle, icon: "paste", disabled: !paste.enabled, run: () => void this.pasteOnMac() }, ...files] },
            {
                items: [
                    { label: w.c("copyFrom"), sub: copy.subtitle, icon: "copyFrom", disabled: !copy.enabled, run: () => void this.copyFromMac() },
                    { label: w.t("openClipboard"), icon: "clipboard", run: () => this.openClipboardSheet() },
                ],
            },
        ]);
    }
    openPickMenu(anchor) {
        const w = this.words;
        this.openMenu(anchor, [{ items: [{ label: w.t("photos"), icon: "photo", run: () => this.pick("photos") }, { label: w.t("files"), icon: "folder", run: () => this.pick("files") }] }]);
    }
    openClipboardSheet() {
        const b = this._backend;
        if (!b)
            return;
        const page = document.createElement(tagNames.clipboard);
        page.host = this._host;
        page.computer = this.isMac ? "mac" : (this.status?.platform ?? "linux");
        page.backend = b;
        page.addEventListener("yoyo-toast", (e) => {
            e.preventDefault();
            this.toast(e.detail);
        });
        this.openSheet(page);
    }
    /** Paste on Mac: this browser's clipboard onto the computer's, then ⌘V (Shift+Insert on Linux) while in control. */
    async pasteOnMac() {
        if (this.clipboardBusy || !this._backend?.putClipboard)
            return;
        const w = this.words;
        let content;
        try {
            content = await readBrowserClipboard(!!this._backend.sendsClipboardFiles);
        }
        catch {
            this.toast(w.t("clipboardReadRefused"));
            return;
        }
        const payload = ClipboardActions.payload(content, this._backend.clipboardFileLimit ?? DEFAULT_FILE_LIMIT, w);
        if ("error" in payload)
            return this.toast(payload.error);
        this.marks.phone = this.phoneCount;
        this.updateClipboardDot();
        await this.sendToComputer(payload.put, true);
    }
    async sendToComputer(put, paste) {
        const ss = this.ss;
        if (!ss || !this._backend?.putClipboard)
            return;
        const w = this.words;
        this.clipboardBusy = true;
        if ("files" in put)
            this.toast(w.c("sendingFiles", { n: put.files.length }));
        try {
            // a paste into the computer is input: watching, the session takes the screen first
            const r = await ss.putClipboard(put, paste, () => this.toast(w.c("pasted")));
            if (r.t === "copied")
                this.toast(w.c("copiedTakeControl"));
            else if (r.t === "sent") {
                this.vibrate([10, 40, 10]);
                this.toast(ClipboardActions.sentMessage(put, r.response.saved, w));
            }
        }
        catch (e) {
            if (!this.handleError(e))
                this.toast(errorText(e, w));
        }
        finally {
            this.clipboardBusy = false;
        }
    }
    /** Copy from Mac: the computer's text / image onto this browser's clipboard; files open the Clipboard sheet. */
    async copyFromMac() {
        const ss = this.ss;
        const b = this._backend;
        if (this.clipboardBusy || !ss?.clipboard || !b)
            return;
        const w = this.words;
        this.clipboardBusy = true;
        // the write needs the click's user activation: the image's bytes may come later (a promise in the ClipboardItem)
        try {
            const { status, move } = await ss.copyFromComputer();
            if (status.item)
                this.marks.mac = status.item.changeCount;
            switch (move.t) {
                case "text":
                    await navigator.clipboard.writeText(move.text);
                    this.toast(w.c("copiedFrom"));
                    break;
                case "image": {
                    if (!b.clipboardImage || typeof ClipboardItem === "undefined")
                        return this.openClipboardSheet();
                    const blob = b.clipboardImage(move.changeCount).then((x) => (x.type === "image/png" ? x : new Blob([x], { type: "image/png" })));
                    await navigator.clipboard.write([new ClipboardItem({ "image/png": blob })]);
                    this.toast(w.c("copiedFrom"));
                    break;
                }
                case "openFiles":
                    this.openClipboardSheet();
                    break;
                case "concealed":
                    this.toast(w.c("concealed"));
                    break;
                case "empty":
                    this.toast(w.c("emptyMessage"));
                    break;
                case "unavailable":
                    this.toast(move.reason ?? w.t("clipboardUnavailable"));
                    break;
                case "nothing":
                    this.toast(w.c("nothingToTake"));
                    break;
            }
        }
        catch (e) {
            if (!this.handleError(e))
                this.toast(e instanceof DOMException ? w.t("clipboardWriteRefused") : errorText(e, w));
        }
        finally {
            this.clipboardBusy = false;
            this.updateClipboardDot();
        }
    }
    pick(source) {
        this.filePicker.accept = source === "photos" ? "image/*,video/*" : "";
        this.filePicker.value = "";
        this.filePicker.click();
    }
    picked() {
        const files = [...(this.filePicker.files ?? [])];
        if (!files.length || !this._backend)
            return;
        const payload = ClipboardActions.payload({ files }, this._backend.clipboardFileLimit ?? DEFAULT_FILE_LIMIT, this.words);
        if ("error" in payload)
            return this.toast(payload.error);
        void this.sendToComputer(payload.put, false);
    }
    // ---------------------------------------------------------------- the stats line, the toast, haptics
    updateStatsTimer() {
        if (!this.activeFlag || this.stats.hidden) {
            if (this.statsTimer)
                clearInterval(this.statsTimer);
            this.statsTimer = null;
            return;
        }
        if (this.statsTimer)
            return;
        this.statsTimer = setInterval(() => {
            if (this.ss)
                this.stats.textContent = this.ss.statsText();
        }, 1000);
    }
    toast(text, ms = 2600) {
        if (this.bareOn)
            return;
        if (this._host.toast)
            return this._host.toast(text);
        this.toastEl.textContent = text;
        this.toastEl.classList.add("shown");
        if (this.toastTimer)
            clearTimeout(this.toastTimer);
        this.toastTimer = setTimeout(() => this.toastEl.classList.remove("shown"), ms);
    }
    vibrate(pattern) {
        try {
            navigator.vibrate?.(pattern);
        }
        catch {
            /* not allowed here */
        }
    }
}
// ---------------------------------------------------------------- helpers
/** A display's name: what the computer calls it, else its kind; else the main display or a number. */
export function displayTitle(d, index, w) {
    if (d.name)
        return d.name;
    if (d.kind === "builtin")
        return w.t("builtinDisplay");
    if (d.kind === "external")
        return w.t("externalDisplay");
    return d.main ? w.t("mainDisplay") : w.t("displayN", { n: index + 1 });
}
/** Its size in pixels, the scale when whole, and whether it is the main one: `3456 × 2234 @2x · Main`. */
export function displaySubtitle(d, w) {
    const px = (v) => (Number.isFinite(v) && Math.abs(v) < 1e9 ? String(Math.round(v)) : "?");
    let s = `${px(d.width * d.scale)} × ${px(d.height * d.scale)}`;
    if (d.scale > 1 && Number.isFinite(d.scale) && d.scale === Math.round(d.scale) && d.scale < 100)
        s += ` @${d.scale}x`;
    if (d.main)
        s += ` · ${w.t("main")}`;
    return s;
}
