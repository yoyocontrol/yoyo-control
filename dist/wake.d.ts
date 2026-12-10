/**
 * The device's display kept on while the Screen page shows a computer (the Screen Wake Lock API: Chrome, Safari
 * 16.4+, Firefox 126+): the picture is drawn on a canvas, which no browser counts as a video playing, so a device left
 * watching — a phone on a stand, a tablet or a TV in full screen — dimmed and locked in the middle of it. A browser
 * without the API sleeps as its system says. The browser takes the lock back by itself whenever the page is hidden;
 * the page asks again when it is active again (`set(true)`).
 */
interface Sentinel {
    release(): Promise<void>;
    addEventListener(type: "release", fn: () => void): void;
}
export interface WakeLockSource {
    request(type: "screen"): Promise<Sentinel>;
}
export declare class WakeKeeper {
    private readonly source;
    private wanted;
    private lock;
    private asking;
    /** `source`: the browser's `navigator.wakeLock` (absent: nothing is done). */
    constructor(source?: WakeLockSource | null | undefined);
    /** Whether the display is held on right now. */
    get held(): boolean;
    /** The display stays on (`on`) or sleeps as the system says. Asking twice asks once. */
    set(on: boolean): void;
}
export {};
