import { type Display } from "@yoyocontrol/screen-web";
import type { ScreenBackend, ScreenHost } from "./contracts.js";
import { YoyoScreenSession } from "./screen-session.js";
import { Words } from "./strings.js";
export declare class YoyoScreenElement extends HTMLElement {
    private _backend;
    private _host;
    private words;
    private built;
    private root;
    private stage;
    private probe;
    private pad;
    private padHint;
    private clip;
    private dim;
    private overlay;
    private pbadge;
    private loupe;
    private fsButton;
    private badges;
    private badge;
    private vpill;
    private cpill;
    private snd;
    private vol;
    private sndTimer;
    private hintPill;
    private zoomHint;
    private stats;
    private conn;
    private spinner;
    private note;
    private empty;
    private bar;
    private lead;
    private trail;
    private buttons;
    private toastEl;
    private keys;
    private keybar;
    private keybarButtons;
    private clipKeys;
    private filePicker;
    private scrim;
    private sheet;
    private menu;
    private ss;
    private pictureInput;
    private keyInput;
    private unsubscribe;
    /** The display rendered last (a new one renders the page; a state of the same one only its button). */
    private displayShown;
    /** What `yoyo-control` said last (said again only when it changes). */
    private controlSaid;
    private trackpad;
    private fullScreen;
    private desktopFull;
    /** The host's picture alone in the element's box (`immersive`). */
    private immersiveOn;
    /** The picture and nothing else, inside the host's own page (`bare`). */
    private bareOn;
    /** The host's take, asked before the status came: taken as soon as it does. */
    private takeWhenKnown;
    private mode;
    private lensScale;
    private zoomedBefore;
    private layoutBox;
    private hostRect;
    private padPointers;
    private chromeFade;
    private toastTimer;
    private hintTimer;
    private hint;
    private wasMac;
    private wasActive;
    private clipboardShown;
    private macCountKnown;
    private readonly marks;
    private clipboardBusy;
    private phoneHintAsked;
    private statsTimer;
    private resize;
    private layoutQueued;
    private readonly off;
    /** The computer this page shows. Setting it (re)starts the page. */
    get backend(): ScreenBackend | null;
    set backend(b: ScreenBackend | null);
    /** The app around the page: theme, words, errors, preferences. */
    get host(): ScreenHost;
    set host(h: ScreenHost);
    /** The headless session under the page (null before a backend): its state, its commands, its picture. */
    get session(): YoyoScreenSession | null;
    connectedCallback(): void;
    disconnectedCallback(): void;
    static readonly observedAttributes: string[];
    attributeChangedCallback(name: string, _was: string | null, value: string | null): void;
    /**
     * The picture and nothing else, for a host that shows it inside its own page (also the `bare` attribute): no pill,
     * buttons, dock, hints or toasts, no input (the element lets pointers through to the host), the keys never focused,
     * the computer's sound not started (it starts when `bare` goes off, as the page opening would). Control this page
     * held is given back as it goes on. Off again: the page as it was set (`immersive`, the control policy), on the same
     * stream.
     */
    get bare(): boolean;
    set bare(on: boolean);
    /** The pill's button from the host's own ("Take over" on its page): takes the screen as that button does (a touch
     *  device leaves `immersive` for the page's trackpad and keys, `yoyo-immersive` says so). Asked before the page knows
     *  the computer, it takes it as soon as it does. Nothing while `bare`, or when the screen is this page's already. */
    takeControl(): void;
    /** Where the picture is in the element (px, the element's own coordinates), laid out at its current size now — a
     *  host animating the element between two boxes reads it after the change, before the next frame. */
    get pictureRect(): {
        x: number;
        y: number;
        width: number;
        height: number;
    };
    /** The picture's own size in px (0 × 0 before the first). */
    get pictureSize(): {
        width: number;
        height: number;
    };
    /**
     * The picture alone in the element's box, as full screen shows it, without asking the browser for full screen: for
     * a host whose page is the whole view already (also the `immersive` attribute). A touch device: view only, as full
     * screen is there (the pill's button leaves it into control). A mouse: the control policy stays as it is. The
     * button that leaves full screen leaves it; `yoyo-immersive` (`detail: { on: false, by: "exit" | "control" }`) says
     * so when the page left by itself (not when the host set it).
     */
    get immersive(): boolean;
    set immersive(on: boolean);
    /** Shows / hides the stats line (a three-finger tap does it on touch devices). */
    toggleStats(): void;
    /** The gesture card for the current mode. */
    showGestures(): void;
    private get status();
    private get statusError();
    private refreshStatus;
    private get currentDisplay();
    private get canShow();
    private get canControl();
    /** Taps and keys go to the computer. */
    private get controlling();
    /** A real input would take the screen now (not view only, not watching another device's control). */
    private get canTake();
    private get viewOnly();
    /** The picture alone with a mouse (still to the control policy): full screen there, or the host's `immersive`. */
    private get alone();
    /** `host.controlPolicy: "explicit"`: only the pill's button takes the screen. */
    private get explicit();
    /** A finger on the picture clicks where it lands: touch mode, and mouse mode on a device with a touch screen too (an
     *  iPad, a touch laptop: the mouse clicks, drags and scrolls as always, a finger taps, drags and scrolls with two). */
    private get directTouch();
    private get activeFlag();
    private get ns();
    private pref;
    private setPref;
    private get isMac();
    private sessionOptions;
    private applyTheme;
    private build;
    private roundButton;
    private setIcon;
    /** Words that follow the language and whose computer it is. */
    private relabel;
    private start;
    /** The page stops for good (control goes back). */
    private stop;
    /** What the session said changed. */
    private changed;
    /** What happened, as the page says it (a toast, a haptic, the pill nudged, the keyboard). */
    private noticed;
    private becameActive;
    private wentInactive;
    /** The element's own listeners (once, as it is built). */
    private wireEvents;
    /** The page's listeners on the document and the window (while it runs). */
    private listen;
    private close;
    /** The pill's button (Take Control / Take Over: explicit, so another device's control too). In full screen: back to
     *  the page first, then the take. */
    private takeControlTapped;
    /** The control pill's button (the explicit policy): the keyboard and any drag go, the screen goes back, and the
     *  page watches again — the same picture, nothing reopened. */
    private stopControlTapped;
    /** Tells the session whether the page is view only now; into view only: the keyboard, the trackpad and the zoom go
     *  (the session gives control back), then the page as it is. */
    private viewOnlyChanged;
    private render;
    /** What shows instead of the picture: loading, unreachable, unavailable, the Screen Recording permission. */
    private renderEmpty;
    private requestPermissions;
    private renderConnection;
    private updateChrome;
    private updateDisplayButton;
    private queueLayout;
    /** Portrait: the picture at the top, the trackpad surface under it (the badges at its top), the buttons in a row at
     *  the bottom (the dock), also when wide. Full screen: the picture alone. */
    private layout;
    private displayAspect;
    private get imageSize();
    /** The picture as it shows now (zoomed: bigger than its frame), in the clip's coordinates. */
    private get shown();
    private get clipboardOn();
    /** The picture's size changed (the session's picture laid itself out again): the page around it too. */
    private pictureArrived;
    private drawnPointer;
    private displaySize;
    /** A click shows at once where it lands: a ring spreads (Reduce Motion: it only fades). */
    private showClick;
    private updateLoupe;
    private colorCache;
    private loupeColors;
    private badgeKind;
    private updatePointerBadge;
    private leanTimer;
    private scrollAxis;
    private trackpadHost;
    /** The pointer goes to `p` at once: this page sent it there. */
    private moveCursor;
    /** The first finger came down on the trackpad / picture, or the last one lifted: the session's (a touch takes the
     *  screen when it may; `deferTake`: a touch on the picture in touch mode, which may be a pinch), and the page's own —
     *  the hint goes, a soft keyboard goes at a touch. */
    private touches;
    private nudgePill;
    private local;
    /** An event's point in the clip (the picture's box: what `PictureInput` reads). */
    private inClip;
    /** The event started on a button in the stage (not the picture's). */
    private onButton;
    /** A pointer on the stage: a finger on the trackpad is the trackpad's; on the picture (a finger, a mouse) the
     *  picture's input (`PictureInput`). */
    private pointerDown;
    private pointerMove;
    private pointerUp;
    /** A tap on the picture that isn't input: in view only the chrome shows; else it says what a tap does here. */
    private pictureTapped;
    private showZoomHint;
    private zoomHintHide;
    private hideZoomHint;
    private handleError;
    private get isKeyboardUp();
    /** With a mouse and keyboard, typing goes to the hidden field: it keeps the focus. On a device with a touch screen
     *  too, only a mouse press focuses it (else its soft keyboard would come back each time it is put away). */
    private refocusKeys;
    /** The keyboard button: up (taking the screen when watching: typing is input; the keyboard comes up at once, as the
     *  tap allows, and what is typed meanwhile waits for the take) or away. */
    private toggleKeyboard;
    private showKeyboard;
    private keyboardShown;
    /** The key bar sits on top of the soft keyboard (the visual viewport's bottom). */
    private placeKeyBar;
    private buildKeyBar;
    private relabelKeyBar;
    private toggleModifier;
    private updateModifierKeys;
    private sendKey;
    private switchMode;
    private updateModeButton;
    private showCardOnce;
    private openCard;
    private toggleFullScreen;
    /** Full screen on a touch device: the picture alone, view only (control given back), landscape where it can lock. */
    private setFullScreen;
    /** The host's `immersive`: the picture alone in the element's box (no browser full screen asked). */
    private setImmersive;
    /** The host's `bare`: the picture and nothing else, view only; off: the page as it is set, on the same stream. */
    private setBare;
    /** The page leaves the host's picture alone by itself: its exit button, or (a touch device) into control. */
    private leaveImmersive;
    /** Full screen with a mouse: the picture alone, still in control. */
    private setDesktopFull;
    private fullscreenChanged;
    private updateFsButton;
    /** The full-screen button and the badges show; in view-only full screen they fade after a moment. */
    private showChrome;
    private toggleSound;
    private updateSoundButton;
    /** The speaker beside the pill while the dock is away (`soundBadge`): heard now / quiet / muted; a tap is its switch.
     *  "Heard" follows the sound itself, so it is looked at four times a second while it shows. */
    private updateSoundBadge;
    private openMenu;
    private openSheet;
    private closeOverlays;
    /** The More menu: what the dock doesn't show (gestures, display, clipboard, sound, full screen). */
    private openMoreMenu;
    private openDisplayMenu;
    private selectDisplay;
    /** The session's clipboard changed (it came or went, its state): the buttons, the hints, the dot. */
    private clipboardChanged;
    /** What this browser's clipboard holds, when it lets the page look without asking (Chrome with the permission granted). */
    private phoneClipboard;
    private showPhoneHintIfNew;
    private phoneCount;
    private phoneKind;
    private updateClipboardDot;
    private showHint;
    private hintAction;
    private showHintText;
    private hideHint;
    private hintTapped;
    private openClipboardMenu;
    private openPickMenu;
    private openClipboardSheet;
    /** Paste on Mac: this browser's clipboard onto the computer's, then ⌘V (Shift+Insert on Linux) while in control. */
    private pasteOnMac;
    private sendToComputer;
    /** Copy from Mac: the computer's text / image onto this browser's clipboard; files open the Clipboard sheet. */
    private copyFromMac;
    private pick;
    private picked;
    private updateStatsTimer;
    private toast;
    private vibrate;
}
/** A display's name: what the computer calls it, else its kind; else the main display or a number. */
export declare function displayTitle(d: Display, index: number, w: Words): string;
/** Its size in pixels, the scale when whole, and whether it is the main one: `3456 × 2234 @2x · Main`. */
export declare function displaySubtitle(d: Display, w: Words): string;
