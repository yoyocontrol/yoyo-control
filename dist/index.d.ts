export * from "./headless.js";
export * from "./strings.js";
export { LoupeView, type LoupeSource } from "./loupe.js";
export { YoyoScreenElement, displayTitle, displaySubtitle } from "./screen-element.js";
export { YoyoClipboardElement, tagNames } from "./clipboard-element.js";
/** Registers `<yoyo-screen>` and `<yoyo-clipboard>` (once; another name for either is the host's choice). */
export declare function defineElements(names?: {
    screen?: string;
    clipboard?: string;
}): void;
