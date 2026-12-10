import { CursorModel, type CursorPart, type Display } from "@yoyocontrol/screen-web";
import { caughtUp, pointerGrow, Zoom, type Point, type Rect, type Size } from "./gestures.js";
import { FALLBACK_POINTER, FALLBACK_POINTER_SIZE } from "./icons.js";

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
export const POINTER_IDLE_MS = 3000;

const reducedMotion = () => typeof matchMedia === "function" && matchMedia("(prefers-reduced-motion: reduce)").matches;

export class ScreenPicture {
  /** The picture, positioned at `rect` in the box (clips the zoomed picture). */
  readonly root: HTMLDivElement;
  /** The canvas the stream is drawn into. */
  readonly canvas: HTMLCanvasElement;
  /** Over the picture: the pointer. */
  readonly pointerLayer: HTMLDivElement;
  /** `contain`: centred in the box; `fill`: the whole box (it has the picture's shape already). */
  fit: "contain" | "fill" = "contain";
  /** Where the pointer is when none is drawn (a trackpad's own pointer): the zoom follows it. */
  pointerFallback: () => Point | null = () => null;
  /** The drawn pointer's scale (a magnifier over it). */
  private lens = 1;

  private readonly zoomLayer: HTMLDivElement;
  private readonly cursorImg: HTMLImageElement;
  private box: HTMLElement | null = null;
  private resize: ResizeObserver | null = null;
  private imageSize: Size = { width: 0, height: 0 };
  private _zoom = new Zoom();
  private followed: Point | null = null;
  private placed: Rect = { x: 0, y: 0, width: 0, height: 0 };
  private readonly cursor = new CursorModel();
  private cursorPart: CursorPart | null = null;
  private localCursor: { p: Point; at: number } | null = null;
  private pointerAt = "";
  private pointerIdle: ReturnType<typeof setTimeout> | null = null;
  private readonly holds = new Set<string>();
  private shows = true;
  private readonly listeners = new Set<(c: PictureChange) => void>();

  constructor(private readonly source: PictureSource) {
    const div = (cls: string) => {
      const d = document.createElement("div");
      d.className = cls;
      return d;
    };
    this.root = div("yoyo-picture");
    Object.assign(this.root.style, { position: "absolute", left: "0", top: "0", width: "0", height: "0", overflow: "hidden", contain: "strict" });
    this.zoomLayer = div("yoyo-picture-zoom");
    Object.assign(this.zoomLayer.style, { position: "absolute", left: "0", top: "0", transformOrigin: "0 0", willChange: "transform" });
    this.canvas = document.createElement("canvas");
    this.canvas.className = "yoyo-picture-canvas";
    this.canvas.setAttribute("role", "img");
    Object.assign(this.canvas.style, { display: "block", width: "100%", height: "100%" });
    this.zoomLayer.append(this.canvas);
    this.pointerLayer = div("yoyo-picture-pointer");
    Object.assign(this.pointerLayer.style, { position: "absolute", inset: "0", pointerEvents: "none", zIndex: "3" });
    this.cursorImg = document.createElement("img");
    this.cursorImg.className = "yoyo-pointer";
    this.cursorImg.alt = "";
    this.cursorImg.hidden = true;
    this.cursorImg.draggable = false;
    Object.assign(this.cursorImg.style, { position: "absolute", left: "0", top: "0", willChange: "transform", transformOrigin: "var(--hx, 0) var(--hy, 0)" });
    this.pointerLayer.append(this.cursorImg);
    this.root.append(this.zoomLayer, this.pointerLayer);
  }

  // ---------------------------------------------------------------- the host's box

  /** Puts the picture in `box` (it fills it as `fit` says, following its size). */
  mount(box: HTMLElement): void {
    if (this.box === box) return;
    this.unmount();
    this.box = box;
    box.append(this.root);
    if (typeof ResizeObserver === "function") {
      this.resize = new ResizeObserver(() => this.layout());
      this.resize.observe(box);
    }
    this.layout();
  }

  /** Takes it out of its box (the stream goes on drawing into the canvas). */
  unmount(): void {
    if (this.pointerIdle) clearTimeout(this.pointerIdle);
    this.pointerIdle = null;
    this.resize?.disconnect();
    this.resize = null;
    this.root.remove();
    this.box = null;
  }

  /** A host's layer between the picture and the pointer (a dimmer, a magnifier's canvas). */
  insertUnderPointer(el: Element): void {
    this.root.insertBefore(el, this.pointerLayer);
  }

  subscribe(fn: (c: PictureChange) => void): () => void {
    this.listeners.add(fn);
    return () => this.listeners.delete(fn);
  }

  private emit(c: PictureChange): void {
    for (const fn of [...this.listeners]) fn(c);
  }

  // ---------------------------------------------------------------- where it is

  /** The picture's own size in px (0 × 0 before the first). */
  get size(): Size {
    return { ...this.imageSize };
  }

  /** Its aspect: the picture's, else the display's (before the first picture), else 16:10. */
  get aspect(): number {
    if (this.imageSize.width > 0 && this.imageSize.height > 0) return this.imageSize.width / this.imageSize.height;
    const d = this.source.display();
    return d && d.width > 0 && d.height > 0 ? d.width / d.height : 1.6;
  }

  /** Where the picture is in the box (px, the box's own coordinates), laid out at the box's size now. */
  get rect(): Rect {
    this.layout();
    return { ...this.placed };
  }

  /** Where the picture was last laid out (no measuring: cheap in a pointer's move). */
  get placedRect(): Rect {
    return { ...this.placed };
  }

  /** Lays the picture out in its box now (also on its own when the box's size changes). */
  layout(): void {
    const b = this.box;
    if (!b) return;
    const W = b.clientWidth, H = b.clientHeight;
    if (!(W > 0) || !(H > 0)) return;
    const r = this.fit === "fill" ? { x: 0, y: 0, width: W, height: H } : containRect({ width: W, height: H }, this.aspect);
    const p = this.placed;
    if (r.x === p.x && r.y === p.y && r.width === p.width && r.height === p.height) return;
    this.placed = r;
    const s = this.root.style;
    s.left = `${r.x}px`;
    s.top = `${r.y}px`;
    s.width = `${r.width}px`;
    s.height = `${r.height}px`;
    this.layoutZoom(false);
    this.layoutPointer();
    this.emit("layout");
  }

  /** Shows / hides the picture (the session's status: nothing to show). */
  setShown(on: boolean): void {
    if (on === this.shows) return;
    this.shows = on;
    this.root.hidden = !on;
    this.layoutPointer();
  }

  // ---------------------------------------------------------------- zoom

  get zoom(): Zoom {
    return this._zoom;
  }

  /** The picture as it shows now (zoomed: bigger than its frame), in `root`'s coordinates. */
  get shown(): Rect {
    return this._zoom.frame({ width: this.placed.width, height: this.placed.height });
  }

  setZoom(z: Zoom, animated = false): void {
    this._zoom = z;
    this.canvas.setAttribute("aria-valuetext", z.zoomed ? `${z.scale.toFixed(1)}×` : "");
    this.layoutZoom(animated);
    this.layoutPointer();
    this.emit("zoom");
  }

  /** Back to the whole picture. */
  resetZoom(animated = false): void {
    this.setZoom(new Zoom(), animated);
  }

  /** The zoom follows the pointer from where it is now (after a pinch, a double tap). */
  refollow(): void {
    this.followed = this.drawnPointer();
  }

  private layoutZoom(animated: boolean): void {
    const size = { width: this.placed.width, height: this.placed.height };
    const f = this._zoom.frame(size);
    const s = this.zoomLayer.style;
    s.transition = animated && !reducedMotion() ? "transform 0.35s cubic-bezier(.2,.9,.25,1)" : "";
    s.width = `${size.width}px`;
    s.height = `${size.height}px`;
    s.transform = `translate3d(${f.x}px, ${f.y}px, 0) scale(${this._zoom.scale})`;
  }

  private followPointer(): void {
    const p = this.drawnPointer() ?? this.pointerFallback();
    if (!this._zoom.zoomed || this.pinching || !p || (this.followed && p.x === this.followed.x && p.y === this.followed.y)) return;
    this.followed = p;
    const z = this._zoom.copy();
    z.follow(p);
    if (z.equals(this._zoom)) return;
    const jump = Math.hypot((z.center.x - this._zoom.center.x) * this._zoom.scale, (z.center.y - this._zoom.center.y) * this._zoom.scale) > 0.5;
    this._zoom = z;
    this.layoutZoom(jump);
  }

  /** Whether a zoom is being held by a pinch (the pointer doesn't move it then). */
  pinching = false;

  // ---------------------------------------------------------------- the box and the display

  /** Whether a point of the box (px) is on the picture. */
  contains(p: Point): boolean {
    const r = this.placed;
    return this.shows && this.source.canShow() && p.x >= r.x && p.x <= r.x + r.width && p.y >= r.y && p.y <= r.y + r.height;
  }

  /** A point of the box (px) as the display's 0…1, through the zoom. */
  toDisplay(p: Point): Point {
    const r = this.placed;
    return this._zoom.point({ x: p.x - r.x, y: p.y - r.y }, { width: r.width, height: r.height });
  }

  /** The display's point (0…1) in the box (px), through the zoom. */
  fromDisplay(p: Point): Point {
    const f = this.shown;
    return { x: this.placed.x + f.x + p.x * f.width, y: this.placed.y + f.y + p.y * f.height };
  }

  /** A client point (an event's) in the box's px. */
  boxPoint(e: { clientX: number; clientY: number }, boxRect?: DOMRect): Point {
    const r = boxRect ?? this.box?.getBoundingClientRect();
    return r ? { x: e.clientX - r.left, y: e.clientY - r.top } : { x: e.clientX, y: e.clientY };
  }

  /** The display's size in points (the picture's px before the status says). */
  displaySize(): Size {
    const d = this.source.display();
    return d && d.width > 0 ? { width: d.width, height: d.height } : this.size;
  }

  /** Display points per px of the picture as it shows (a finger's or a wheel's scroll in the display's points). */
  displayPointsPerPx(): number {
    const d = this.displaySize();
    const f = this.shown;
    return d.width > 0 && f.width > 0 ? d.width / f.width : 1;
  }

  // ---------------------------------------------------------------- the stream (the session calls these)

  /** A picture was drawn (its size). */
  pictureArrived(w: number, h: number): void {
    const sameAspect = this.imageSize.width > 0 && Math.abs(this.imageSize.width / this.imageSize.height - w / h) < 0.002;
    if (w !== this.imageSize.width || h !== this.imageSize.height) {
      this.imageSize = { width: w, height: h };
      if (!sameAspect) {
        this._zoom = new Zoom();
        this.layoutZoom(false);
        this.layout();
        this.emit("zoom");
      }
      this.emit("size");
    }
    if (this.cursor.picture()) this.cursorPart = null;
    this.emit("frame");
  }

  cursorArrived(c: CursorPart): void {
    this.cursor.cursor(c);
    this.cursorPart = c;
    if (this.localCursor) {
      const display = this.displaySize();
      if (caughtUp({ x: c.x, y: c.y }, this.localCursor.p, display) || performance.now() - this.localCursor.at > 600) this.localCursor = null;
    }
    this.layoutPointer();
  }

  /** A new stream: the pointer starts over. */
  streamOpened(): void {
    this.cursor.streamOpened();
    this.cursorPart = null;
  }

  /** Another display: the pointer and the zoom start over. */
  displayChanged(): void {
    this.cursorPart = null;
    this.setZoom(new Zoom(), false);
  }

  // ---------------------------------------------------------------- the pointer

  /** Whether the stream's pointer is drawn here (cursor parts come). */
  get drawsPointer(): boolean {
    return this.cursor.drawn;
  }

  /** Where the pointer is drawn now (0…1), null when none is (the pictures carry the computer's own). */
  drawnPointer(): Point | null {
    if (!this.cursor.drawn) return null;
    if (this.localCursor) return this.localCursor.p;
    const v = this.cursor.view();
    if (!v || !this.cursorPart) return null;
    return { x: this.cursorPart.x, y: this.cursorPart.y };
  }

  /** Called whenever this page sends the pointer somewhere (a trackpad keeps its own pointer there). */
  onPointerSent: ((p: Point) => void) | null = null;

  /** The pointer goes to `p` at once: this page sent it there (the computer's echo takes over). */
  moveLocalPointer(p: Point): void {
    this.onPointerSent?.(p);
    if (this.cursor.drawn) this.localCursor = { p, at: performance.now() };
    this.layoutPointer();
  }

  /** The drawn pointer's scale (1: as the computer draws it; a magnifier over it makes it bigger). */
  setPointerScale(k: number): void {
    if (k === this.lens) return;
    this.lens = k;
    this.layoutPointer();
  }

  /** Whether the pointer is on show now (drawn, the picture shown). */
  get pointerShown(): boolean {
    return !this.cursorImg.hidden;
  }

  /** The pointer pressed (a held button, a drag): a little smaller. */
  setPointerPressed(on: boolean): void {
    // (pressing animates, letting go is at once)
    this.cursorImg.style.transition = on ? "scale 0.12s" : "";
    this.cursorImg.style.scale = on ? "0.9" : "";
  }

  /** A click landed: the pointer gives a little. */
  pulsePointer(): void {
    if (!this.cursorImg.hidden && !reducedMotion()) this.cursorImg.animate([{ scale: 0.92 }, { scale: 1 }], { duration: 160, easing: "cubic-bezier(.3,1.4,.5,1)" });
  }

  /** Keeps the pointer from fading while `on` (a held drag, a mouse button down); `why` names the holder. */
  holdPointer(why: string, on: boolean): void {
    if (on) this.holds.add(why);
    else this.holds.delete(why);
  }

  /** The pointer moved (or a finger came down): it shows, and fades again once it has rested for a moment. */
  wakePointer(): void {
    // (fading is slow, showing again is at once)
    if (this.cursorImg.style.opacity === "0") this.cursorImg.style.transition = "";
    this.cursorImg.style.opacity = "";
    if (this.pointerIdle) clearTimeout(this.pointerIdle);
    this.pointerIdle = setTimeout(() => {
      this.pointerIdle = null;
      // (held down for a drag: it stays)
      if (!this.holds.size) {
        this.cursorImg.style.transition = "opacity 0.4s";
        this.cursorImg.style.opacity = "0";
      }
      else this.wakePointer();
    }, POINTER_IDLE_MS);
  }

  /** Lays the pointer out where it is now (after the picture moved, a zoom, a cursor part). */
  layoutPointer(): void {
    this.followPointer();
    const f = this.shown;
    const v = this.cursor.view();
    const part = this.cursorPart;
    if (!v || !part || !(f.width > 0) || !this.shows || !this.source.canShow()) {
      this.cursorImg.hidden = true;
    } else {
      const at = this.localCursor?.p ?? { x: part.x, y: part.y };
      const key = `${at.x},${at.y}`;
      if (key !== this.pointerAt) {
        this.pointerAt = key;
        this.wakePointer();
      }
      const known = v.url !== null && v.width > 0 && v.height > 0;
      const w0 = known ? v.width : (FALLBACK_POINTER_SIZE.width / FALLBACK_POINTER_SIZE.height) * (20 / f.height) * (f.height / f.width);
      const h0 = known ? v.height : 20 / f.height;
      const hotX = known ? (at.x - v.left - (this.localCursor ? at.x - part.x : 0)) / v.width : FALLBACK_POINTER_SIZE.hotX;
      const hotY = known ? (at.y - v.top - (this.localCursor ? at.y - part.y : 0)) / v.height : FALLBACK_POINTER_SIZE.hotY;
      const display = this.displaySize();
      const grow = known ? pointerGrow(h0, f.height, display.height > 0 ? display.height : null) : 1;
      const w = w0 * grow * f.width * this.lens, h = h0 * grow * f.height * this.lens;
      const url = v.url ?? FALLBACK_POINTER;
      const img = this.cursorImg;
      if (img.getAttribute("src") !== url) img.src = url;
      img.style.width = `${w}px`;
      img.style.height = `${h}px`;
      img.style.transform = `translate3d(${f.x + at.x * f.width - hotX * w}px, ${f.y + at.y * f.height - hotY * h}px, 0)`;
      img.style.setProperty("--hx", `${hotX * 100}%`);
      img.style.setProperty("--hy", `${hotY * 100}%`);
      img.hidden = false;
    }
    this.emit("pointer");
  }
}

/** The largest rect of `aspect` (width / height) centred in `box`. Pure. */
export function containRect(box: Size, aspect: number): Rect {
  if (!(box.width > 0) || !(box.height > 0) || !(aspect > 0)) return { x: 0, y: 0, width: Math.max(0, box.width), height: Math.max(0, box.height) };
  let width = box.width, height = width / aspect;
  if (height > box.height) {
    height = box.height;
    width = height * aspect;
  }
  return { x: (box.width - width) / 2, y: (box.height - height) / 2, width, height };
}
