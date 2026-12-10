import { modifiersOf, TouchGestures, wheelDelta } from "@yoyocontrol/screen-web";
import { Zoom } from "./gestures.js";
const coarse = () => typeof matchMedia === "function" && matchMedia("(pointer: coarse)").matches;
export class PictureInput {
    session;
    opts;
    touch;
    touchTimer = null;
    fingersOn = new Map();
    pinch = null;
    tapAt = null;
    tapTimer = null;
    mouse = null;
    suppressClick = false;
    boxRect = null;
    constructor(session, opts = {}) {
        this.session = session;
        this.opts = opts;
        this.touch = new TouchGestures((x, y) => this.session.picture.toDisplay({ x, y }), () => this.session.picture.displayPointsPerPx());
    }
    get picture() {
        return this.session.picture;
    }
    get directTouch() {
        return this.opts.directTouch ? this.opts.directTouch() : coarse();
    }
    fingers(down, deferTake) {
        if (this.opts.fingers)
            this.opts.fingers(down, deferTake);
        else
            this.session.fingers(down, deferTake);
    }
    held() {
        return this.mouse !== null || this.fingersOn.size > 0;
    }
    /** Fingers on the picture now. */
    get fingerCount() {
        return this.fingersOn.size;
    }
    /** A mouse button is held on the picture. */
    get mouseDown() {
        return this.mouse !== null;
    }
    /** Everything on its way stops (a gesture, a pending tap). */
    cancel() {
        this.touch.cancel();
        if (this.touchTimer)
            clearTimeout(this.touchTimer);
        this.touchTimer = null;
        if (this.tapTimer)
            clearTimeout(this.tapTimer);
        this.tapTimer = null;
        this.tapAt = null;
    }
    // ---------------------------------------------------------------- wired to a box
    /** Listens on `box` (the element the picture is mounted in). Returns the detach. */
    attach(box) {
        // the box's place measured at a press and kept while something is held (a drag doesn't measure on every move);
        // a hover measures afresh (the page may have scrolled, the box moved)
        const local = (e) => this.picture.boxPoint(e, (this.held() ? this.boxRect : null) ?? undefined);
        const lifted = () => {
            if (!this.held())
                this.boxRect = null;
        };
        const fns = [
            [
                "pointerdown",
                (e) => {
                    const p = e;
                    this.boxRect = box.getBoundingClientRect();
                    if (this.down(p, local(p)))
                        box.setPointerCapture?.(p.pointerId);
                },
            ],
            ["pointermove", (e) => void this.move(e, local(e))],
            ["pointerup", (e) => (this.up(e, local(e), false), lifted())],
            ["pointercancel", (e) => (this.up(e, local(e), true), lifted())],
            ["click", (e) => this.click(e, local(e))],
            ["contextmenu", (e) => this.contextMenu(e, local(e))],
            ["wheel", (e) => this.wheel(e, local(e)), { passive: false }],
            // a touch's default (scrolling the page, a synthesized click) cancelled, except on a host's button over the picture
            ["touchstart", (e) => !onButton(e, box) && e.preventDefault(), { passive: false }],
        ];
        for (const [t, fn, o] of fns)
            box.addEventListener(t, fn, o);
        return () => {
            for (const [t, fn, o] of fns)
                box.removeEventListener(t, fn, o);
            this.cancel();
        };
    }
    // ---------------------------------------------------------------- pointer events (box px)
    /** A pointer came down at `p`; true when it is the picture's (capture it). */
    down(e, p) {
        const s = this.session;
        if (e.pointerType === "touch" || (e.pointerType === "pen" && (this.opts.penIsFinger ? this.opts.penIsFinger() : this.directTouch))) {
            e.preventDefault();
            if ((this.opts.otherFingers?.() ?? 0) === 0 && (this.fingersOn.size > 0 || this.picture.contains(p))) {
                this.fingerDown(e.pointerId, p, e.timeStamp);
                return true;
            }
            return false;
        }
        // a mouse
        s.gesture();
        if (!this.picture.contains(p))
            return false;
        if (!s.controlling) {
            // a press on the picture takes the screen (its click goes once it's taken: `click`)
            s.requestInput();
            this.opts.activity?.("press");
            return false;
        }
        s.pressed(true);
        if (e.button !== 0)
            return false;
        this.opts.mousePressed?.();
        const n = this.picture.toDisplay(p);
        this.mouse = { p: n, cx: e.clientX, cy: e.clientY, dragging: false, mods: s.withSticky(modifiersOf(e)) };
        this.picture.holdPointer("mouse", true);
        return true;
    }
    move(e, p) {
        if (e.pointerType === "mouse")
            this.opts.activity?.("move");
        if (this.fingersOn.has(e.pointerId)) {
            this.fingerMove(e.pointerId, p, e.timeStamp);
            return true;
        }
        const s = this.session;
        if (e.pointerType !== "mouse" || !s.controlling)
            return false;
        if (!this.mouse && !this.picture.contains(p))
            return false;
        const n = this.picture.toDisplay(p);
        const m = this.mouse;
        if (m && !m.dragging && Math.hypot(e.clientX - m.cx, e.clientY - m.cy) > 3) {
            m.dragging = true;
            s.flushClicks();
            s.send({ type: "down", x: m.p.x, y: m.p.y, ...(m.mods.length ? { modifiers: m.mods } : {}) });
            s.takeModifiers();
        }
        s.move(n, m?.dragging ? "left" : undefined);
        this.picture.moveLocalPointer(n);
        return true;
    }
    up(e, p, cancelled) {
        if (this.fingersOn.has(e.pointerId)) {
            this.fingerUp(e.pointerId, p, e.timeStamp, cancelled);
            return true;
        }
        if (e.pointerType !== "mouse")
            return false;
        const s = this.session;
        s.pressed(false);
        const m = this.mouse;
        this.mouse = null;
        this.picture.holdPointer("mouse", false);
        if (m?.dragging && s.controlling) {
            const n = this.picture.toDisplay(p);
            s.send({ type: "up", x: n.x, y: n.y });
            this.suppressClick = true;
        }
        return !!m;
    }
    click(e, p) {
        if (e.pointerType && e.pointerType !== "mouse")
            return;
        if (this.fingersOn.size > 0 || (this.opts.otherFingers?.() ?? 0) > 0)
            return;
        const s = this.session;
        if (!s.controlling) {
            // the press that took the screen: its click goes once the take is through
            if (!s.taking || !this.picture.contains(p))
                return;
            const n = this.picture.toDisplay(p);
            const detail = e.detail;
            const mods = modifiersOf(e);
            s.afterTaken(() => this.clickAt(n, detail, mods));
            return;
        }
        if (this.suppressClick) {
            this.suppressClick = false;
            return;
        }
        if (!this.picture.contains(p))
            return;
        this.clickAt(this.picture.toDisplay(p), e.detail, modifiersOf(e));
    }
    clickAt(n, detail, mods) {
        this.session.mouseClick(n, detail, mods);
        this.opts.clicked?.(n);
    }
    contextMenu(e, p) {
        e.preventDefault();
        if (this.opts.rightClick && !this.opts.rightClick())
            return;
        if (!this.picture.contains(p))
            return;
        const s = this.session;
        const n = this.picture.toDisplay(p);
        const go = () => s.rightClick(n);
        // the press that took the screen: its right-click goes once the take is through
        if (s.controlling)
            go();
        else
            s.afterTaken(go);
    }
    /** true when the wheel was the picture's (the host cancels its default). */
    wheel(e, p) {
        if (!this.picture.contains(p))
            return false;
        e.preventDefault();
        const pic = this.picture;
        // ctrl + wheel is a trackpad's pinch: the picture zooms here (watching too: zooming isn't input)
        if (e.ctrlKey && e.deltaMode === 0) {
            const r = pic.placedRect;
            const at = { x: p.x - r.x, y: p.y - r.y };
            const z = pic.zoom.copy();
            const anchor = pic.zoom.point(at, r);
            z.scale = Zoom.clampedScale(z.scale * Math.exp(-e.deltaY / 100), false);
            if (z.scale < Zoom.SNAP_TO_FIT)
                pic.setZoom(new Zoom(), false);
            else {
                z.place(anchor, at, r);
                pic.setZoom(z, false);
            }
            return true;
        }
        const s = this.session;
        // a scroll on the picture is input: watching, it takes the screen (the scroll goes from the next wheel event)
        if (!s.controlling) {
            if (s.canTake)
                s.requestInput();
            return true;
        }
        const n = pic.toDisplay(p);
        const d = wheelDelta(e.deltaX, e.deltaY, e.deltaMode, pic.displayPointsPerPx(), pic.displaySize().height || 800);
        s.flushClicks();
        s.scrollBy(d.dx, d.dy, n);
        s.pulse();
        return true;
    }
    // ---------------------------------------------------------------- fingers on the picture
    fingerDown(id, p, t) {
        const first = this.fingersOn.size === 0;
        const direct = this.directTouch;
        this.fingersOn.set(id, { start: p, pos: p, t });
        if (first && direct)
            this.fingers(true, true);
        if (first)
            this.opts.activity?.("touch");
        if (this.fingersOn.size === 2) {
            this.touch.cancel();
            const [a, b] = [...this.fingersOn.values()];
            const r = this.picture.placedRect;
            const mid = { x: (a.pos.x + b.pos.x) / 2 - r.x, y: (a.pos.y + b.pos.y) / 2 - r.y };
            this.pinch = { scale: this.picture.zoom.scale, anchor: this.picture.zoom.point(mid, r), dist: Math.max(1, Math.hypot(a.pos.x - b.pos.x, a.pos.y - b.pos.y)) };
            this.picture.pinching = true;
            return;
        }
        if (first && direct && this.session.controlling)
            this.run(this.touch.down(p.x, p.y, t));
    }
    fingerMove(id, p, t) {
        const f = this.fingersOn.get(id);
        if (!f)
            return;
        f.pos = p;
        const s = this.session;
        if (this.pinch && this.fingersOn.size >= 2) {
            const [a, b] = [...this.fingersOn.values()];
            const r = this.picture.placedRect;
            const mid = { x: (a.pos.x + b.pos.x) / 2 - r.x, y: (a.pos.y + b.pos.y) / 2 - r.y };
            const dist = Math.hypot(a.pos.x - b.pos.x, a.pos.y - b.pos.y);
            const z = this.picture.zoom.copy();
            z.scale = Zoom.clampedScale((this.pinch.scale * dist) / this.pinch.dist, true);
            z.place(this.pinch.anchor, mid, r);
            this.picture.setZoom(z, false);
            return;
        }
        if (this.directTouch && this.fingersOn.size === 1) {
            if (s.controlling)
                this.run(this.touch.move(p.x, p.y, t));
            // watching: a drag on the picture is input (a pinch isn't): it takes the screen
            else if (s.canTake && Math.hypot(p.x - f.start.x, p.y - f.start.y) >= 10)
                s.requestInput();
        }
    }
    fingerUp(id, p, t, cancelled) {
        const f = this.fingersOn.get(id);
        if (!f)
            return;
        this.fingersOn.delete(id);
        const pic = this.picture;
        const direct = this.directTouch;
        if (this.pinch) {
            if (this.fingersOn.size < 2) {
                this.pinch = null;
                pic.pinching = false;
                const z = pic.zoom.copy();
                z.scale = Zoom.clampedScale(z.scale, false);
                if (z.scale < Zoom.SNAP_TO_FIT)
                    pic.setZoom(new Zoom(), true);
                else {
                    z.clampCenter();
                    pic.setZoom(z, true);
                }
                pic.refollow();
                // the finger left on the glass does nothing more this touch
                this.fingersOn.clear();
                if (direct)
                    this.fingers(false, false);
            }
            return;
        }
        const s = this.session;
        const quick = t - f.t < 350 && Math.hypot(p.x - f.start.x, p.y - f.start.y) < 10 && !cancelled;
        if (direct && s.controlling) {
            if (cancelled)
                this.touch.cancel();
            else
                this.run(this.touch.up(p.x, p.y, t));
            if (quick)
                this.opts.clicked?.(pic.toDisplay(p));
        }
        else if (direct && quick && s.canTake) {
            // watching: a tap on the picture is input: it takes the screen (this tap clicks nothing)
            s.requestInput();
        }
        else if (quick) {
            // the picture's own: a double tap fits (or zooms in there); a tap is the host's
            const prev = this.tapAt;
            if (prev && t - prev.t < 350 && Math.hypot(p.x - prev.p.x, p.y - prev.p.y) < 40) {
                this.tapAt = null;
                if (this.tapTimer)
                    clearTimeout(this.tapTimer);
                this.tapTimer = null;
                this.doubleTapped(p);
            }
            else {
                this.tapAt = { t, p };
                if (this.tapTimer)
                    clearTimeout(this.tapTimer);
                this.tapTimer = setTimeout(() => {
                    this.tapTimer = null;
                    this.opts.tapped?.();
                }, 360);
            }
        }
        if (this.fingersOn.size === 0 && direct)
            this.fingers(false, false);
    }
    doubleTapped(p) {
        const pic = this.picture;
        const r = pic.placedRect;
        if (pic.zoom.zoomed)
            pic.setZoom(new Zoom(), true);
        else {
            const z = new Zoom(Zoom.DOUBLE_TAP_SCALE, pic.zoom.point({ x: p.x - r.x, y: p.y - r.y }, r));
            z.clampCenter();
            pic.setZoom(z, true);
            pic.refollow();
        }
        this.opts.zoomed?.();
    }
    run(actions) {
        const s = this.session;
        for (const a of actions) {
            if (a.t === "scroll")
                s.scrollBy(a.dx, a.dy, { x: a.x, y: a.y }, a.phase, a.vx, a.vy, true);
            else
                s.click(a.t, { x: a.x, y: a.y });
        }
        if (this.touchTimer)
            clearTimeout(this.touchTimer);
        const d = this.touch.deadline;
        if (d !== null)
            this.touchTimer = setTimeout(() => this.run(this.touch.tick(performance.now())), Math.max(0, d - performance.now()) + 5);
    }
}
/** The event started on a button inside `box` (a host's own, over the picture). */
function onButton(e, box) {
    for (const n of e.composedPath()) {
        if (n === box)
            return false;
        if (n instanceof HTMLButtonElement || n instanceof HTMLInputElement)
            return true;
    }
    return false;
}
