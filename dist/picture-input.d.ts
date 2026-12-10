import { type Point } from "./gestures.js";
import type { YoyoScreenSession } from "./screen-session.js";
/**
 * Input on the picture itself, without drawing anything: a mouse clicks, double-clicks, right-clicks, drags and scrolls
 * where it points (a ⌃-wheel — a trackpad's pinch — zooms the picture); a finger, where `directTouch` says so, taps
 * where it lands (a double tap double-clicks, a held finger right-clicks), drags to scroll, and two pinch to zoom (a
 * double tap on a picture that isn't for input fits it or zooms in there). Zooming and panning are never input.
 * Without control, the first real input asks the session (`requestInput`: it takes the screen under the input policy,
 * is dropped under the explicit one).
 *
 * Points are the picture's box's px (the element `session.picture` is mounted in). A host that has no pointer handling
 * of its own calls `attach(box)`; one that routes events itself (a trackpad beside the picture) calls `down` / `move`
 * / `up` / `click` / `contextMenu` / `wheel` with the box's points. What it shows (a ring where a click landed, a hint
 * after a tap that isn't input) is the host's: the callbacks say when.
 */
export interface PictureInputOptions {
    /** A finger on the picture clicks where it lands (else it only zooms and pans). Default: on a device whose main
     *  pointer is coarse. */
    directTouch?: () => boolean;
    /** A pen counts as a finger (default: as `directTouch`). */
    penIsFinger?: () => boolean;
    /** A mouse right-click goes to the computer (default true). */
    rightClick?: () => boolean;
    /** Fingers down elsewhere (a host's trackpad): a mouse click that follows them is theirs, not the picture's. */
    otherFingers?: () => number;
    /** The first finger came down / the last lifted (default: `session.fingers`; a host adds its own, then calls it). */
    fingers?: (down: boolean, deferTake: boolean) => void;
    /** A click landed at `p` (the display's 0…1): show it. */
    clicked?: (p: Point) => void;
    /** A tap on the picture that wasn't input (it watches, or fingers don't click here): a host's hint. */
    tapped?: () => void;
    /** A double tap zoomed the picture in or back. */
    zoomed?: () => void;
    /** The pointer moved or a finger / button came down on the picture: wake the host's fading chrome. `press`: a press
     *  on the picture while it isn't in control. */
    activity?: (kind: "move" | "touch" | "press") => void;
    /** A mouse button went down on the picture in control: where typing goes may want the focus. */
    mousePressed?: () => void;
}
export declare class PictureInput {
    private readonly session;
    private readonly opts;
    private readonly touch;
    private touchTimer;
    private readonly fingersOn;
    private pinch;
    private tapAt;
    private tapTimer;
    private mouse;
    private suppressClick;
    private boxRect;
    constructor(session: YoyoScreenSession, opts?: PictureInputOptions);
    private get picture();
    private get directTouch();
    private fingers;
    private held;
    /** Fingers on the picture now. */
    get fingerCount(): number;
    /** A mouse button is held on the picture. */
    get mouseDown(): boolean;
    /** Everything on its way stops (a gesture, a pending tap). */
    cancel(): void;
    /** Listens on `box` (the element the picture is mounted in). Returns the detach. */
    attach(box: HTMLElement): () => void;
    /** A pointer came down at `p`; true when it is the picture's (capture it). */
    down(e: PointerEvent, p: Point): boolean;
    move(e: PointerEvent, p: Point): boolean;
    up(e: PointerEvent, p: Point, cancelled: boolean): boolean;
    click(e: MouseEvent, p: Point): void;
    private clickAt;
    contextMenu(e: MouseEvent, p: Point): void;
    /** true when the wheel was the picture's (the host cancels its default). */
    wheel(e: WheelEvent, p: Point): boolean;
    private fingerDown;
    private fingerMove;
    private fingerUp;
    private doubleTapped;
    private run;
}
