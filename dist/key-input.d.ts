import type { YoyoScreenSession } from "./screen-session.js";
/**
 * Typing to the computer from a text field of the host's (a hidden `<textarea>`: a hardware keyboard while it has the
 * focus, a phone's soft keyboard when it is focused without `inputmode="none"`): keys with their modifiers (screen-web's
 * `keyInput`; a plain character with a sticky modifier armed is the shortcut, ⌘C), typed text, IME composition (the
 * committed text only), a phone's Delete. Every one is a real input (`requestInput`: watching, it takes the screen
 * under the input policy, and goes once it's taken). Draws nothing; where the field is and when it has the focus are the
 * host's (`focusForKeys` / `showSoftKeyboard` help).
 */
export declare class KeyInput {
    private readonly session;
    readonly field: HTMLTextAreaElement | HTMLInputElement;
    private composing;
    private readonly off;
    /** Called after a key or text went (a host's hint may go). */
    sent: (() => void) | null;
    constructor(session: YoyoScreenSession, field: HTMLTextAreaElement | HTMLInputElement);
    detach(): void;
    /** The field takes the keys of a hardware keyboard, no soft keyboard coming up (`inputmode="none"`). */
    focusForKeys(): void;
    /** The soft keyboard comes up (from a tap; iOS Safari only shows it from one). */
    showSoftKeyboard(): void;
    /** The field has the focus (in its root: a shadow root's active element counts). */
    get hasFocus(): boolean;
    /** A soft keyboard is up for it (the focus, without `inputmode="none"`). */
    get softKeyboardUp(): boolean;
    private get live();
    private keyDown;
    private typed;
    private compositionEnd;
}
