import { keyInput, resetField, textInput } from "@yoyocontrol/screen-web";
/**
 * Typing to the computer from a text field of the host's (a hidden `<textarea>`: a hardware keyboard while it has the
 * focus, a phone's soft keyboard when it is focused without `inputmode="none"`): keys with their modifiers (screen-web's
 * `keyInput`; a plain character with a sticky modifier armed is the shortcut, ⌘C), typed text, IME composition (the
 * committed text only), a phone's Delete. Every one is a real input (`requestInput`: watching, it takes the screen
 * under the input policy, and goes once it's taken). Draws nothing; where the field is and when it has the focus are the
 * host's (`focusForKeys` / `showSoftKeyboard` help).
 */
export class KeyInput {
    session;
    field;
    composing = false;
    off = [];
    /** Called after a key or text went (a host's hint may go). */
    sent = null;
    constructor(session, field) {
        this.session = session;
        this.field = field;
        for (const [k, v] of Object.entries({ autocapitalize: "off", autocomplete: "off", autocorrect: "off", spellcheck: "false", enterkeyhint: "enter" }))
            if (!field.hasAttribute(k))
                field.setAttribute(k, v);
        const on = (type, fn) => {
            field.addEventListener(type, fn);
            this.off.push(() => field.removeEventListener(type, fn));
        };
        on("keydown", (e) => this.keyDown(e));
        on("input", (e) => this.typed(e));
        on("compositionstart", () => (this.composing = true));
        on("compositionend", (e) => this.compositionEnd(e));
        resetField(field);
    }
    detach() {
        for (const f of this.off.splice(0))
            f();
    }
    /** The field takes the keys of a hardware keyboard, no soft keyboard coming up (`inputmode="none"`). */
    focusForKeys() {
        this.field.setAttribute("inputmode", "none");
        this.field.focus({ preventScroll: true });
    }
    /** The soft keyboard comes up (from a tap; iOS Safari only shows it from one). */
    showSoftKeyboard() {
        resetField(this.field);
        if (this.hasFocus)
            this.field.blur();
        this.field.removeAttribute("inputmode");
        this.field.focus({ preventScroll: true });
    }
    /** The field has the focus (in its root: a shadow root's active element counts). */
    get hasFocus() {
        const root = this.field.getRootNode();
        return root.activeElement === this.field;
    }
    /** A soft keyboard is up for it (the focus, without `inputmode="none"`). */
    get softKeyboardUp() {
        return this.hasFocus && !this.field.hasAttribute("inputmode");
    }
    get live() {
        return this.session.controlling || this.session.canTake;
    }
    keyDown(e) {
        const s = this.session;
        // a key is input: watching, it takes the screen and goes once it's taken
        if (!this.live)
            return;
        const k = keyInput({ key: e.key, code: e.code, metaKey: e.metaKey, ctrlKey: e.ctrlKey, altKey: e.altKey, shiftKey: e.shiftKey, isComposing: e.isComposing || this.composing, keyCode: e.keyCode }, !s.isMac);
        if (!k) {
            // a plain character with a sticky modifier armed is a shortcut (⌘C)
            if (s.modifiers.size && e.key.length === 1 && !e.isComposing && !this.composing) {
                e.preventDefault();
                const ch = e.key;
                s.requestInput(() => s.shortcut(ch));
            }
            return;
        }
        e.preventDefault();
        s.requestInput(() => {
            s.keyInput(k);
            this.sent?.();
        });
    }
    typed(e) {
        const s = this.session;
        const t = textInput(e.inputType, e.data ?? null, this.composing || e.isComposing);
        if (t && this.live) {
            // typed text is input: watching, it takes the screen and goes once it's taken
            s.requestInput(() => {
                if (t.type === "type" && s.modifiers.size && [...(t.text ?? "")].length === 1)
                    s.shortcut(t.text);
                else {
                    if (t.type === "key")
                        s.keyInput(t);
                    else
                        s.type(t.text ?? "");
                    this.sent?.();
                }
            });
        }
        if (!this.composing)
            resetField(this.field);
    }
    compositionEnd(e) {
        this.composing = false;
        const text = (e.data ?? "").replaceAll("​", "");
        if (text && this.live)
            this.session.requestInput(() => this.session.type(text));
        resetField(this.field);
    }
}
