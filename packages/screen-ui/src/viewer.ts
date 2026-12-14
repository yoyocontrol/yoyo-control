import type { ControlDevice, Controller, ControlRole } from "@yoyocontrol/screen-web";
import type { Words } from "./strings.js";

/**
 * Several devices watching the same computer's screen (docs/REMOTE.md「控制权」): one controls, the others watch. The
 * status / `screen.control` say who holds it (`controllerDevice`); a device that isn't the holder is a viewer: its
 * touches send nothing, and a pill says who controls with a one-tap Take Over (iOS `ScreenControlModel`). Pure.
 */
export type { ControlRole };

export class ControlModel {
  role: ControlRole = { t: "free" };
  /** `controllerSince` of this device's last take (a status from before it saying another holds is stale). */
  private tookSince: number | null = null;

  get isViewer(): boolean {
    return this.role.t === "other";
  }

  static roleOf(controller: Controller, device: ControlDevice | null | undefined, me: string | null): ControlRole {
    if (controller === "agent") return { t: "agent" };
    if (controller !== "user") return { t: "free" };
    if (device && me && device.id !== me) return { t: "other", name: device.name ?? null };
    return { t: "me" };
  }

  /** A status or a `screen.control`: who holds it now. Returns the holder's name when another device took over from this one. */
  status(controller: Controller, device: ControlDevice | null | undefined, since: number | null | undefined, me: string | null): { tookOver: string | null } | null {
    const next = ControlModel.roleOf(controller, device, me);
    if (next.t === "other" && since != null && this.tookSince !== null && since < this.tookSince) return null;
    return this.move(next);
  }

  /** This device took control (the control request's answer). */
  took(controller: Controller, device: ControlDevice | null | undefined, since: number | null | undefined, me: string | null): { tookOver: string | null } | null {
    if (controller === "user") this.tookSince = since ?? null;
    return this.status(controller, device, since, me);
  }

  /** An input was refused: another device holds control. */
  refused(device: ControlDevice): { tookOver: string | null } | null {
    return this.move({ t: "other", name: device.name ?? null });
  }

  private move(next: ControlRole): { tookOver: string | null } | null {
    const was = this.role;
    this.role = next;
    return was.t === "me" && next.t === "other" ? { tookOver: next.name } : null;
  }

  /** The holder's name to show: its own, else "Another iPhone" / "Another iPad" for the generic names, else "Another device". */
  static displayName(name: string | null | undefined, words: Words): string {
    const n = name?.trim();
    if (!n) return words.t("anotherDevice");
    if (n === "iPhone") return words.t("anotherIPhone");
    if (n === "iPad") return words.t("anotherIPad");
    return n;
  }
}

/**
 * When the Screen page takes the screen (iOS `ScreenControlPolicy`): it opens as a viewer and takes control only at a
 * real input — the first touch on the trackpad or the picture, a click, a scroll on the picture, the keyboard button,
 * a key or typed text, a paste into the computer. Opening, coming back, a status or `screen.control`, zooming or panning
 * the picture, full screen and turning the phone are not input and never ask. At an input the user wins over
 * automation (an agent's control is taken); another device's control is only taken with Take Over.
 *
 * `controlling`: input goes now; `viewer`: another device holds control; `canTake`: input is possible here
 * (Accessibility granted, not view only, not a viewer). `"go"`: the input goes; `"take"`: take the screen, then it goes;
 * `"nudge"`: the pill with the button is nudged, nothing goes; `"ignore"`: nothing can take it.
 *
 * `explicit` (`host.controlPolicy: "explicit"`, iOS `YoyoControlPolicy.explicit`): a page that watches until asked. An
 * input without control never takes the screen and is dropped here: the pill is nudged, and only its button takes
 * (Take Control, Take Over). Pure.
 */
export function controlAnswer(controlling: boolean, viewer: boolean, canTake: boolean, explicit = false): "go" | "take" | "nudge" | "ignore" {
  if (controlling) return "go";
  if (viewer) return "nudge";
  if (!canTake) return "ignore";
  return explicit ? "nudge" : "take";
}

/**
 * What the pill at the top says (with its button) while the page doesn't control (iOS `ScreenControlPolicy.pill`):
 * `free` "View only · Take Control", `agent` "Agent is using the screen · Take Over", `other` "<name> is controlling ·
 * Take Over". null in control (the badge says "You have control") or when input isn't possible here (`canControl`:
 * the picture shows, Accessibility is granted, not a phone turned to landscape). Full screen counts as not in control.
 */
export function controlPill(controlling: boolean, canControl: boolean, role: ControlRole): { t: "free" } | { t: "agent" } | { t: "other"; name: string | null } | null {
  if (controlling || !canControl) return null;
  if (role.t === "other") return { t: "other", name: role.name };
  return role.t === "agent" ? { t: "agent" } : { t: "free" };
}

/**
 * A refusal because someone else is using the computer right now (409 `code: "input-elsewhere"`: a person at it, another
 * remote-control app…): the input waited (it was dropped), control stays. `app`: the app it came from, when named;
 * `atComputer`: its own keyboard / mouse.
 */
export function inputElsewhere(error: unknown): { app: string | null; atComputer: boolean } | null {
  const body = (error as { body?: unknown } | null)?.body as { code?: unknown; elsewhere?: unknown } | undefined;
  if (!body || body.code !== "input-elsewhere") return null;
  const e = (body.elsewhere ?? {}) as { app?: unknown; source?: unknown };
  const app = typeof e.app === "string" && e.app.trim() ? e.app.trim() : null;
  return { app, atComputer: e.source === "hardware" };
}

/** A refusal because another device holds control (409 `code: "controlled-elsewhere"` with `controllerDevice`). */
export function controlledElsewhere(error: unknown): ControlDevice | null {
  const body = (error as { body?: unknown } | null)?.body as { code?: unknown; controllerDevice?: unknown } | undefined;
  if (!body || body.code !== "controlled-elsewhere") return null;
  const d = body.controllerDevice as { id?: unknown; name?: unknown } | undefined;
  if (!d || typeof d.id !== "string" || !d.id.trim()) return null;
  return typeof d.name === "string" ? { id: d.id, name: d.name } : { id: d.id };
}
