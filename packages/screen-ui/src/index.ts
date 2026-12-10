// @yoyocontrol/screen-ui: a computer's screen for the web. Its headless part (`@yoyocontrol/screen-ui/headless`,
// re-exported here): YoyoScreenSession, ScreenPicture, PictureInput, KeyInput and the pure models — a host draws its
// own UI on them. And, built on that part only, the Screen page and the Clipboard page as Web Components
// (<yoyo-screen>, <yoyo-clipboard>): the iOS kit's UX, for an app that doesn't draw its own. No framework.
import { tagNames, YoyoClipboardElement } from "./clipboard-element.js";
import { YoyoScreenElement } from "./screen-element.js";

export * from "./headless.js";
export * from "./strings.js";
export { LoupeView, type LoupeSource } from "./loupe.js";
export { YoyoScreenElement, displayTitle, displaySubtitle } from "./screen-element.js";
export { YoyoClipboardElement, tagNames } from "./clipboard-element.js";

/** Registers `<yoyo-screen>` and `<yoyo-clipboard>` (once; another name for either is the host's choice). */
export function defineElements(names: { screen?: string; clipboard?: string } = {}): void {
  const reg = globalThis.customElements;
  if (!reg) return;
  const screen = names.screen ?? tagNames.screen, clipboard = names.clipboard ?? tagNames.clipboard;
  if (!reg.get(screen)) reg.define(screen, class extends YoyoScreenElement {});
  if (!reg.get(clipboard)) reg.define(clipboard, class extends YoyoClipboardElement {});
  tagNames.screen = screen;
  tagNames.clipboard = clipboard;
}

defineElements();
