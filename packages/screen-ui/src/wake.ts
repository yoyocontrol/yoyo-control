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

export class WakeKeeper {
  private wanted = false;
  private lock: Sentinel | null = null;
  private asking = false;

  /** `source`: the browser's `navigator.wakeLock` (absent: nothing is done). */
  constructor(private readonly source: WakeLockSource | null | undefined = typeof navigator === "undefined" ? null : (navigator as Navigator & { wakeLock?: WakeLockSource }).wakeLock) {}

  /** Whether the display is held on right now. */
  get held(): boolean {
    return this.lock !== null;
  }

  /** The display stays on (`on`) or sleeps as the system says. Asking twice asks once. */
  set(on: boolean): void {
    this.wanted = on;
    if (!on) {
      const l = this.lock;
      this.lock = null;
      void l?.release().catch(() => {});
      return;
    }
    if (!this.source || this.lock || this.asking) return;
    this.asking = true;
    this.source.request("screen").then(
      (l) => {
        this.asking = false;
        // (not wanted any more while the browser was answering)
        if (!this.wanted) return void l.release().catch(() => {});
        this.lock = l;
        // the browser took it back (the page was hidden): the next `set(true)` asks again
        l.addEventListener("release", () => {
          if (this.lock === l) this.lock = null;
        });
      },
      () => {
        // refused (a battery saver, the page not in front): the display sleeps as usual
        this.asking = false;
      },
    );
  }
}
