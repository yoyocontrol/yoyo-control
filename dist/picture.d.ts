import { type CursorPart, type Display } from "@yoyocontrol/screen-web";
import { Zoom, type Point, type Rect, type Size } from "./gestures.js";
/**
 * The computer's picture in a host's box (the web `YoyoScreenPictureView`): a canvas the stream is drawn into and the
 * computer's pointer over it — nothing else (no buttons, no hints, no colours of its own but black where the picture
 * isn't). `YoyoScreenSession` makes one (`session.picture`); the host puts it in an element of its own
 * (`mount(box)`, the box positioned: `position: relative | absolute | fixed`) and lays the box out as it likes. The
 * picture fits the box (`fit: "contain"`, the default: centred, the rest of the box left empty — the box's own
 * background shows there and behind the picture before its first frame; or `"fill"`, for a box the host already gave
 * the picture's shape).
 *
 * It says where the picture landed (`rect`, in the box's px) and how big it is (`size`, its own px), zooms
 * (`zoom` / `setZoom`: the shown part follows the pointer), and maps between the box and the display (`toDisplay`,
 * `fromDisplay`: the display's 0…1). The pointer is drawn from the stream's cursor parts (a picture that carries its own
 * pointer draws none), moves at once where this page sent it (`moveLocalPointer`), fades once it has stood still for
 * 3 s and shows again when it moves or a finger comes down (`wakePointer`). Changes: `subscribe` ("size": the picture's
 * own size; "frame": a picture was drawn — every frame, keep it cheap; "layout": where it is in the box; "zoom";
 * "pointer": the pointer moved or changed).
 *
 * Layers: `root` (positioned at `rect`, clipped) holds the picture (`canvas`, zoomed) and, over it, `pointerLayer`. A
 * host's own layer between the two (a dimmer, a magnifier) goes in with `insertUnderPointer(el)`; one over everything
 * as a child of `root` after them.
 */
export type PictureChange = "size" | "frame" | "layout" | "zoom" | "pointer";
/** What the picture asks of its session. */
export interface PictureSource {
    /** The display shown (its size in points: the pointer's scale). */
    display(): Display | null;
    /** The status lets the picture show (the session knows the computer, Screen Recording is granted). */
    canShow(): boolean;
}
/** The drawn pointer fades once it has stood still this long, and shows again as soon as it moves. */
export declare const POINTER_IDLE_MS = 3000;
export declare class ScreenPicture {
    private readonly source;
    /** The picture, positioned at `rect` in the box (clips the zoomed picture). */
    readonly root: HTMLDivElement;
    /** The canvas the stream is drawn into. */
    readonly canvas: HTMLCanvasElement;
    /** Over the picture: the pointer. */
    readonly pointerLayer: HTMLDivElement;
    /** `contain`: centred in the box; `fill`: the whole box (it has the picture's shape already). */
    fit: "contain" | "fill";
    /** Where the pointer is when none is drawn (a trackpad's own pointer): the zoom follows it. */
    pointerFallback: () => Point | null;
    /** The drawn pointer's scale (a magnifier over it). */
    private lens;
    private readonly zoomLayer;
    private readonly cursorImg;
    private box;
    private resize;
    private imageSize;
    private _zoom;
    private followed;
    private placed;
    private readonly cursor;
    private cursorPart;
    private localCursor;
    private pointerAt;
    private pointerIdle;
    private readonly holds;
    private shows;
    private readonly listeners;
    constructor(source: PictureSource);
    /** Puts the picture in `box` (it fills it as `fit` says, following its size). */
    mount(box: HTMLElement): void;
    /** Takes it out of its box (the stream goes on drawing into the canvas). */
    unmount(): void;
    /** A host's layer between the picture and the pointer (a dimmer, a magnifier's canvas). */
    insertUnderPointer(el: Element): void;
    subscribe(fn: (c: PictureChange) => void): () => void;
    private emit;
    /** The picture's own size in px (0 × 0 before the first). */
    get size(): Size;
    /** Its aspect: the picture's, else the display's (before the first picture), else 16:10. */
    get aspect(): number;
    /** Where the picture is in the box (px, the box's own coordinates), laid out at the box's size now. */
    get rect(): Rect;
    /** Where the picture was last laid out (no measuring: cheap in a pointer's move). */
    get placedRect(): Rect;
    /** Lays the picture out in its box now (also on its own when the box's size changes). */
    layout(): void;
    /** Shows / hides the picture (the session's status: nothing to show). */
    setShown(on: boolean): void;
    get zoom(): Zoom;
    /** The picture as it shows now (zoomed: bigger than its frame), in `root`'s coordinates. */
    get shown(): Rect;
    setZoom(z: Zoom, animated?: boolean): void;
    /** Back to the whole picture. */
    resetZoom(animated?: boolean): void;
    /** The zoom follows the pointer from where it is now (after a pinch, a double tap). */
    refollow(): void;
    private layoutZoom;
    private followPointer;
    /** Whether a zoom is being held by a pinch (the pointer doesn't move it then). */
    pinching: boolean;
    /** Whether a point of the box (px) is on the picture. */
    contains(p: Point): boolean;
    /** A point of the box (px) as the display's 0…1, through the zoom. */
    toDisplay(p: Point): Point;
    /** The display's point (0…1) in the box (px), through the zoom. */
    fromDisplay(p: Point): Point;
    /** A client point (an event's) in the box's px. */
    boxPoint(e: {
        clientX: number;
        clientY: number;
    }, boxRect?: DOMRect): Point;
    /** The display's size in points (the picture's px before the status says). */
    displaySize(): Size;
    /** Display points per px of the picture as it shows (a finger's or a wheel's scroll in the display's points). */
    displayPointsPerPx(): number;
    /** A picture was drawn (its size). */
    pictureArrived(w: number, h: number): void;
    cursorArrived(c: CursorPart): void;
    /** A new stream: the pointer starts over. */
    streamOpened(): void;
    /** Another display: the pointer and the zoom start over. */
    displayChanged(): void;
    /** Whether the stream's pointer is drawn here (cursor parts come). */
    get drawsPointer(): boolean;
    /** Where the pointer is drawn now (0…1), null when none is (the pictures carry the computer's own). */
    drawnPointer(): Point | null;
    /** Called whenever this page sends the pointer somewhere (a trackpad keeps its own pointer there). */
    onPointerSent: ((p: Point) => void) | null;
    /** The pointer goes to `p` at once: this page sent it there (the computer's echo takes over). */
    moveLocalPointer(p: Point): void;
    /** The drawn pointer's scale (1: as the computer draws it; a magnifier over it makes it bigger). */
    setPointerScale(k: number): void;
    /** Whether the pointer is on show now (drawn, the picture shown). */
    get pointerShown(): boolean;
    /** The pointer pressed (a held button, a drag): a little smaller. */
    setPointerPressed(on: boolean): void;
    /** A click landed: the pointer gives a little. */
    pulsePointer(): void;
    /** Keeps the pointer from fading while `on` (a held drag, a mouse button down); `why` names the holder. */
    holdPointer(why: string, on: boolean): void;
    /** The pointer moved (or a finger came down): it shows, and fades again once it has rested for a moment. */
    wakePointer(): void;
    /** Lays the pointer out where it is now (after the picture moved, a zoom, a cursor part). */
    layoutPointer(): void;
}
/** The largest rect of `aspect` (width / height) centred in `box`. Pure. */
export declare function containRect(box: Size, aspect: number): Rect;
