# @yoyocontrol/screen-ui

A Yoyo Control computer's screen for the web, in two layers:

- **`@yoyocontrol/screen-ui/headless`** — the screen without any UI: `YoyoScreenSession` (status, control, sound,
  displays, clipboard, input), its `ScreenPicture` (the picture and the computer's pointer in a box of yours),
  `PictureInput` / `KeyInput` / `TrackpadGestures` (input worked out, nothing drawn) and the pure models. Every
  control, word and colour is yours. The web counterpart of the iOS kit's `YoyoScreenSession` + `YoyoScreenPictureView`.
- **`<yoyo-screen>` and `<yoyo-clipboard>`** (the package's main entry) — the iOS kit's Screen page and Clipboard page
  as framework-free Web Components, built on the headless layer alone: for an app that doesn't draw its own, and the
  example of a host.

The media engine is [`@yoyocontrol/screen-web`](../screen-web) (stream, H.264 on WebCodecs, acks, smooth playout, sound,
input).

## Headless: your own UI

```ts
import { YoyoScreenSession, PictureInput, KeyInput } from "@yoyocontrol/screen-ui/headless";

const screen = new YoyoScreenSession(backend, {        // a ScreenBackend, below
  controlPolicy: "explicit",                           // watch until asked; "input" (default): a real input takes it
  preferencesNamespace: "myapp.screen.",
  handleError: (e) => false,
});
screen.picture.mount(document.querySelector("#picture")!); // a positioned box of yours; the picture fits it (contain)
const input = new PictureInput(screen);                // mouse and fingers on the picture
const detach = input.attach(document.querySelector("#picture")!);
const keys = new KeyInput(screen, document.querySelector("textarea#keys")!); // typing, from a hidden field of yours

screen.subscribe((what) => render());                  // "status" | "control" | "connection" | "audio" | "display" | …
screen.onNotice((n) => n.t === "tookOver" && toast(`${n.name ?? "Another device"} took over`));
screen.start();
// …
takeButton.onclick = () => screen.takeControl();
giveBackButton.onclick = () => screen.releaseControl();
screen.stop();
```

**The picture** (`screen.picture`, a `ScreenPicture`): a canvas the stream is drawn into and the computer's pointer
over it, nothing else; the library decodes, times, catches up, syncs the sound and lowers the quality when this device
can't keep up. `mount(box)` / `unmount()`; `fit` (`"contain"`: centred, the box's own background around it; `"fill"`);
`rect` (where the picture is in the box now, px — read it after moving the box to animate between two places),
`size` (its own px), `aspect`, `zoom` / `setZoom(z, animated)` / `resetZoom()`, `toDisplay(p)` / `fromDisplay(p)` (box
px ⇄ the display's 0…1), `contains(p)`, `insertUnderPointer(el)` (a layer of yours between the picture and the pointer:
a dimmer, a magnifier), `subscribe` (`"size" | "frame" | "layout" | "zoom" | "pointer"`; "frame" at every picture drawn).

**State** (read any time; `subscribe` says what changed):

| | |
| --- | --- |
| `status`, `statusError`, `platform`, `isMac` | the computer's last status (`docs/PROTOCOL.md`), why there is none |
| `canShow`, `canControl` | the picture can show; input is possible at all (Accessibility) |
| `phase()`, `hasPicture`, `locked` | the connection (screen-web's `Phase`: live, reconnecting with why, unavailable with when), a picture drawn, the console locked |
| `role`, `controllerSince` | who holds the screen as this device sees it: `me`, `agent`, `other` (with `name`), `free` |
| `controlling`, `canTake`, `taking`, `explicit` | input goes from here; a real input could take it; a take on its way; the policy |
| `viewOnly` (settable) | nothing takes the screen (a phone's full screen, the picture inside your page); setting it gives back what this session took |
| `quiet` (settable) | no sound for now (the picture as a still-life inside your page) |
| `hasAudio`, `audioOn`, `audioPlaying`, `audioHeard`, `audioVolume` | the computer has sound this browser can play; on; its state; heard now (look a few times a second while you show it); 0…1 |
| `displays`, `display`, `displayId` | the displays, the one shown |
| `clipboard`, `clipboardOn` | the computer's clipboard (`ClipboardState`), whether it works here |
| `modifiers` | the sticky ⌘ ⇧ ⌥ ⌃ (a key bar's) |
| `device`, `active`, `started` | this device as the computer knows it; running and shown |

**Notices** (`onNotice`): `took` (`byInput`), `tookOver` (`name`), `noLongerControl`, `nudge` (an input without control
was dropped: point at your take button), `pairingOpen`, `editableFocused` (a click focused a text field: a soft keyboard
may come up), `permissionPrompted`, `failed` (`error`, `during`). The words are yours.

**Commands**: `start()`, `stop()`, `pause()` / `resume()` (with `followsPage: false`; by default it stops when the page
is hidden or left and comes back when shown), `refreshStatus()`, `retryConnection()`, `requestPermissions()`,
`takeControl()`, `releaseControl()`, `requestInput(then?)` (a real input: under the input policy it takes the screen,
then `then` runs), `setAudioOn(on)` (at a gesture), `setAudioVolume(v)`, `gesture()` (a user gesture: a held sound
starts), `selectDisplay(id)`, `toggleModifier(m)`; input in the display's 0…1, in control: `click(kind, p)`,
`mouseClick(p, detail, mods)`, `rightClick(p)`, `move(p, button?)`, `scroll(step, p)` (a trackpad's),
`scrollBy(dx, dy, p, phase?, vx?, vy?)`, `pulse()` (playback stays interactive a moment: a wheel's step), `drag(step)`, `key(name)`, `keyInput(input)`, `type(text)`, `shortcut(ch)`,
`paste()`, `send(input)`; the clipboard: `putClipboard(put, paste?, pasted?)`, `copyFromComputer()`;
`readBrowserClipboard(files)`; `statsText()`.

**Input, worked out but not drawn**: `PictureInput` (a mouse clicks, double-clicks, right-clicks, drags and scrolls
where it points, ⌃-wheel zooms; a finger with `directTouch` taps where it lands, holds to right-click, drags to scroll,
two pinch to zoom; a double tap on a picture that isn't for input fits or zooms in; callbacks `clicked(p)`, `tapped()`,
`zoomed()`, `activity(kind)` for what you show), `KeyInput` (`focusForKeys()`, `showSoftKeyboard()`,
`softKeyboardUp`), `TrackpadGestures` (the iOS trackpad: give it a `TrackpadHost` that calls the session), `Loupe` and
`Drop` (where and how much a magnifier magnifies), `controlPill`, `controlAnswer`, `soundBadge` (pure answers).

## `<yoyo-screen>`

What the page does:

- the live picture, zoomable (pinch, ⌃-wheel on a desktop; the shown part follows the pointer; a double tap fits);
  a dimmed still with why while it reconnects; Retry when a display can't be shown; the Screen Recording and
  Accessibility permission notes with "Request permissions";
- who controls: in control a badge ("You have control"); not in control a pill with an explicit button — "View only ·
  Take Control" (nobody holds it), "Agent is using the screen · Take Over", "X is controlling · Take Over" (another
  device: only this button takes it) — also in full screen, where the button leaves full screen into control
  (`controlPill`; a phone turned to landscape and a computer without Accessibility show the badge alone); "X took
  over" with a haptic. The page opens as a viewer and otherwise takes the screen only at a real input — the first
  touch on the trackpad, a click or scroll on the picture (a tap or drag in touch mode), the keyboard button, a key or
  typed text, a paste into the computer — over an agent too; opening, zooming or panning the picture, full screen and
  turning the phone never take it (`controlAnswer`; the pad says "Touch to take control.");
- touch devices: the **trackpad** under the picture (pointer follows the finger with acceleration and tremor
  smoothing, tap / double tap / two-finger tap, hold-to-drag, tap-to-drag, three-finger drag with drag lock, edge
  move, two-finger scroll with phases and momentum) or **touch** mode (tap where you click), switched on the bar, each
  with its gestures card that opens by itself the first time; the **liquid-drop loupe** over the pointer (WebGL2;
  a plain magnifier without it or with Reduce Transparency; no wobble with Reduce Motion); a three-finger tap shows
  the stats line;
- the client-drawn pointer fades once it has stood still for 3 s and shows again as soon as it moves or a finger
  comes down;
- mouse and keyboard devices: click, double-click, right-click, drag, wheel and type on the picture itself; on a
  device with a touch screen too (an iPad with a trackpad, a touch laptop) a finger works as in touch mode (tap
  where you click, drag, two-finger scroll, pinch to zoom);
- the soft keyboard with a key bar (sticky ⌘ ⇧ ⌥ ⌃, Esc, Tab, arrows, Paste on Mac / Copy from Mac — a long press on
  Paste offers Photos… / Files… —, hide); it comes up by itself when a click focuses a text field (`focus`; `host.autoKeyboard: false`: only from its
  button); with a mouse and keyboard typing goes to the computer (on a device with a touch screen too: after a
  mouse press, and the keyboard button shows, so its soft keyboard never comes back by itself and can be put away); IME
  composition sends committed text only;
- the clipboard: a menu (Paste on Mac, Photos…, Files…, Copy from Mac, Open clipboard) with a dot for news, a hint
  capsule when the computer copies something, the Clipboard sheet;
- the dock: one capsule at the bottom (close | trackpad / touch, keyboard, More); More holds full screen, the sound
  toggle (remembered), the display menu, the clipboard menu and the gestures card (the dot for clipboard news shows on
  More too); full screen (a phone: view only like a video, also when turned
  to landscape; a desktop: keeps control, the picture alone with the dock away); hidden pages / the back-forward cache give control back and close the stream;
- the device's display stays on while the page shows the computer (the Screen Wake Lock API where the browser has it:
  a canvas is no video to a browser, so a device left watching would dim and lock; `host.keepAwake: false` leaves it
  to the system);
- the computer's sound (when it is on) starts by itself on a page reached by a tap in the same document — a host's
  own button opened it — as well as at the first touch on the page: a page that is only watched is never touched;
- where the dock is away (full screen, `immersive`) a speaker beside the pill says whether the computer is heard now
  ("Sound"), on with nothing to hear ("Quiet") or turned off ("Muted"), and a tap on it is the switch; while the sound
  is on a slider beside it sets how loud it plays on this device (kept: `<ns>AudioVolume`); it fades and comes back
  with the pill;
- a page that watches until asked (`host.controlPolicy: "explicit"`): an input without control is dropped and the pill
  nudged, only the pill's button takes the screen, and in control the pill reads "You have control · Stop" — Stop
  gives the screen back and the page watches again. The picture and its stream are the same through both: nothing
  reopens between watching and controlling;
- the picture alone in the element's box (`immersive`, property and attribute): what full screen shows, without asking
  the browser for full screen — for a host whose page is the whole view already. A touch device: view only, the
  pill's button leaves it into control; a mouse: the control policy as it is. Its exit button leaves it;
- the picture and nothing else (`bare`, property and attribute): no pill, buttons, dock, hints or toasts, pointers go
  through to the host, the keys are never focused and the computer's sound isn't started — for a host that shows the
  live picture inside its own page (a call's picture) and turns it into the page in place: `bare` off, the same stream
  and canvas, the sound starts. Control this page held is given back when `bare` goes on. `takeControl()` is the
  pill's button from the host's own ("Take over"; asked before the computer's status, it takes it when it comes);
  `pictureRect` is where the picture is in the element at its current size (read it after moving the element, to
  animate between two boxes); `yoyo-picture` says when the picture's size changes;
- a device with a touch screen (`any-pointer: coarse`, also a computer whose touch monitor isn't its main pointer):
  the pills' buttons, the speaker, its slider and the corner button are a finger's size; a computer with only a mouse
  keeps the small ones.

## Quick start

```html
<yoyo-screen style="position: fixed; inset: 0"></yoyo-screen>
<script type="module">
  import "@yoyocontrol/screen-ui"; // registers <yoyo-screen> and <yoyo-clipboard>
  const screen = document.querySelector("yoyo-screen");
  screen.host = { language: "en", onClose: () => history.back() };
  screen.backend = myBackend; // a ScreenBackend, below
</script>
```

The element fills its box; give it one (it handles safe areas itself with `viewport-fit=cover`).

## A backend

A `ScreenBackend` is how the page reaches one computer. Required: `cacheScope`, `status()`, `transport(route)`; the
rest are optional (input and control default to `POST /input` / `POST /control` on the transport; no `clipboard`
hides the clipboard, no `focus` keeps the keyboard from coming up by itself).

```ts
import type { ScreenBackend } from "@yoyocontrol/screen-ui";
import { requestError } from "@yoyocontrol/screen-web";

const api = (path: string, init: RequestInit = {}) =>
  fetch(`/api/computer${path}`, { credentials: "same-origin", ...init });

const backend: ScreenBackend = {
  cacheScope: "my-mac",
  async status() {
    const res = await api("/screen");
    if (!res.ok) throw await requestError(res);
    return res.json();
  },
  // /stream, /stream/ack, /audio, /frame, /input, /control: the page asks, the transport maps
  transport: () => ({ fetch: (path, init) => api(path, init) }),
  async focus() {
    const res = await api("/screen/focus");
    if (!res.ok) throw await requestError(res);
    return res.json();
  },
  async clipboard() {
    const res = await api("/clipboard");
    if (!res.ok) throw await requestError(res);
    return res.json();
  },
  async putClipboard(put) {
    const res = await api("/clipboard", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(put) });
    if (!res.ok) throw await requestError(res);
    return res.json();
  },
  events() {
    // your account's event stream, filtered to screen.control / screen.state / clipboard.changed (wire JSON)
    return myEventStream();
  },
};
```

Errors are `RequestError`s (screen-web): the page reads `status` (401, 409 with `code: "controlled-elsewhere"`…).
`ScreenHost.handleError` sees every error first (return true to handle it, e.g. sign in again on 401).

### More than one way: `ScreenRouting` and `Connector`

A backend with a shortcut next to a way that always works returns a `ScreenRouting` from `makeRouting()`; the page
asks it which way a stream goes, waits up to `decisionWaitMs` for a decision, moves the stream and the sound when the
way changes and reports failures. `Connector` is the ready-made one (the iOS kit's YoyoConnect): you give it the
ways' fallback and a `ConnectSource` (candidates, a probe, release, `ended` for a link session):

```ts
import { candidate, Connector, ConnectWays } from "@yoyocontrol/screen-ui";

const tunnel = candidate({ kind: "tunnel", id: "tunnel" });
makeRouting() {
  const ways = new ConnectWays(tunnel, null, [tunnel]);
  const c = new Connector(ways, {
    candidates: async () => ({ candidates: [candidate({ kind: "link", id: "link" })], fresh: true }),
    probe: async (cand, signal) => ({ t: "reached", link: await dialMyLink(signal) }),
    release: (link) => link?.close(),
    ended: (link) => link.closed.then(() => true),
  });
  c.linkPossible = true;
  return c;
}
```

`screenLink(route)` then returns the `ScreenLink` for the link's route — screen-web's interface;
[`@yoyocontrol/link-web`](../link-web)'s `linkScreen(session)` makes one from a uu Link session over WebRTC. The
page's stream (`video.open`, each picture's decoder verdict back as `frameDecoded`), sound (`audio.open`), pointer,
input (straight into the link's media layer) and control (`control.take` / `control.release`) then go over it; the
playout report rides on it every 2 s. Return the same object while the session lasts. `demo/link-way.js`
(`withLinkWay(httpBackend, { signal, fingerprint, credential })`) is a complete two-way backend: link-web dialing
through a signaling URL, next to the backend's HTTP way.

### What the page measures

The stats line (three-finger tap, `toggleStats()`) is screen-web's `statsLines`, what the iOS app shows: codec, fps,
KB/s, decode ms, the way (`link lan`, or the route's `label`), the connection; the playout (pace, gaps, arrival
gaps, hitches, stalls, buffer, jitter, cap, drops) with a latency estimate; the link's own `link:` numbers or the
server's network grade; the sound (depth, buffer, underruns, drops, kbps). The playout report the computer gets
carries a `NetSampler`'s `net` (route, `navigator.connection` where the browser has it, input round trips over HTTP,
failures, bytes) and the sound's report; A/V sync (`AVSyncDriver`) runs while the sound plays (not for a display
whose `kind` is `virtual`). When the decoder here can't keep up, the page asks for a smaller, slower stream
(screen-web's `StreamLevels`: 1920 @60, 1600 @30, 1280 @30) and tries the full one again after 3 minutes.

## The host

```ts
screen.host = {
  language: "zh-Hans",                 // or "en"; default: the browser's
  strings: { takeOver: "接手" },        // any string by key (src/strings.ts), in the language in use
  theme: { accent: "#0a84ff" },        // --yoyo-<name>
  colorScheme: null,                   // "light" | "dark" | null (the system's)
  agentName: "Claude",                 // "Claude is using the screen", "Copied by Claude"
  handleError: (e) => false,
  toast: undefined,                    // your own notices instead of the page's toast
  preferencesNamespace: "Yoyo",        // localStorage keys: <ns>Audio, <ns>DeviceId, <ns>TouchMode, <ns>GestureCard2Shown…
  deviceId: undefined,                 // default: a random id kept in <ns>DeviceId
  deviceName: undefined,               // default: "Chrome on Mac"
  onClose: () => history.back(),       // shows the close button (or set the `closable` attribute)
  autoKeyboard: true,                  // false: the soft keyboard only from its button, never by itself
  keepAwake: true,                     // false: this device's display dims and locks as its system says while the page shows
  controlPolicy: "input",              // "explicit": watches until asked — only the pill's button takes the screen, Stop gives it back
};
```

### Theme variables

Set on the element (or through `host.theme` without the prefix). Light and dark defaults are built in.

| variable | what |
| --- | --- |
| `--yoyo-font`, `--yoyo-mono` | the text and the stats line's fonts |
| `--yoyo-background` | the page behind everything |
| `--yoyo-picture-background` | behind the picture before the first frame |
| `--yoyo-text`, `--yoyo-text-secondary`, `--yoyo-text-tertiary` | text |
| `--yoyo-accent`, `--yoyo-on-accent` | buttons, the loupe's armed tint, icons in cards; text on it |
| `--yoyo-success`, `--yoyo-danger` | "You have control"; errors |
| `--yoyo-glass`, `--yoyo-glass-solid`, `--yoyo-glass-border`, `--yoyo-glass-shadow`, `--yoyo-glass-blur` | the glass buttons, badges and pills (solid with Reduce Transparency) |
| `--yoyo-pad`, `--yoyo-pad-border` | the trackpad surface |
| `--yoyo-sheet`, `--yoyo-sheet-grouped`, `--yoyo-separator`, `--yoyo-scrim` | sheets and menus |
| `--yoyo-key`, `--yoyo-key-bar` | the key bar over the soft keyboard |
| `--yoyo-radius` | the large corner radius |

### Strings

English and Simplified Chinese are built in (`STRINGS`, the iOS kit's wording; "iPhone" there is "this device"
here). Keys ending in `Mac` have an `Other` twin for a computer that isn't a Mac (a Linux desktop says "Desktop",
"Paste on Computer"); which one shows follows the status's `platform`.

## Events

| event | `detail` |
| --- | --- |
| `yoyo-close` | — (the close button) |
| `yoyo-control` | `{ controller, mine }` after every render |
| `yoyo-status` | the `ScreenStatus` after every answer |
| `yoyo-immersive` | `{ on: false, by: "exit" \| "control" }` when the page left `immersive` by itself (its exit button; a touch device going into control) |
| `yoyo-picture` | `{ width, height }` when the picture's size changes |
| `yoyo-toast` (from `<yoyo-clipboard>`) | the text, when the host has no `toast`; `preventDefault()` to show it yourself |

Methods: `toggleStats()`, `showGestures()`, `takeControl()`. Properties: `immersive`, `bare` (also attributes),
`pictureRect`, `pictureSize`, `session` (the headless `YoyoScreenSession` underneath; read only).

## `<yoyo-clipboard>`

```ts
const page = document.createElement("yoyo-clipboard");
page.host = host;
page.computer = "mac";      // or "linux"…
page.backend = backend;     // needs clipboard(); putClipboard / clipboardImage / clipboardFile when you have them
```

Files dropped on it or pasted into it go to the computer (with `sendsClipboardFiles`).

## `ScreenPreview`

A list row's model: `state` (`live` with who controls, `asleep`, `needsPermission`, `unavailable`, `action`,
`absent`), `image` (an object URL of the main display, every 5 s while shown), `line()`.

```ts
const preview = new ScreenPreview(backend, host);
preview.start(() => drawRow(preview.state, preview.image));
// …
preview.stop();
```

## Demo

```sh
npm install                                   # at the repo root
npm -w packages/screen-web run build
npm -w packages/screen-ui run build
node packages/screen-ui/demo/serve.mjs        # http://localhost:8790/
```

An in-memory computer (`demo/fake-backend.js`) draws a desktop, encodes it with WebCodecs and serves it as the
stream's parts. Query: `?lang=zh`, `?scheme=dark`, `?state=agent|viewer|unavailable|permission`, `?clipboard=1`,
`?stats=1`, `?card=1`. Open it on a phone on the same network for the touch gestures.

With a uu Link way next to it (`demo/link-way.js`; build `packages/link-web` too):

```sh
link/target/release/uu-link-probe serve-rtc --screen-clip <clip>   # prints fingerprint and signal URL
# http://localhost:8790/?stats=1&link=http://127.0.0.1:47830/rtc&fp=<fingerprint>
```

`--screen-clip` is a looped H.264 clip (format in `link/tools/probe/src/main.rs`; the end-to-end test makes one with
the browser's encoder). Kill the probe and the page falls back to the in-memory way; start it again and it comes back.

## Develop

```sh
npm -w packages/screen-ui test
npm -w packages/screen-ui run typecheck
npm -w packages/screen-ui run e2e      # headless Chrome: <yoyo-screen>, the Connector, link-web ↔ uu-link-probe serve-rtc
npm -w packages/screen-ui run e2e:control   # headless Chrome on the demo: who takes the screen (no take on open, the pill's button, full screen, first input, the explicit policy, immersive, bare, a strict page policy (`?csp=1`); `-- --devtools <port>`: a Chrome already running)
```

The end-to-end test (`test/e2e/run.mjs`) mounts `<yoyo-screen>` with the demo's two-way backend, checks the page goes
on the link and its pictures decode (real H.264, `frameDecoded` verdicts, the stats line), kills the probe and checks
the page plays on the HTTP way, starts the probe again (same identity) and checks it comes back to the link. It needs
`cargo build --release -p uu-link-probe` in `link/`, the `.wasm` (`npm -w packages/link-web run wasm`) and Chrome.

## Install

From npm: It depends on `@yoyocontrol/screen-web`; add `@yoyocontrol/link-web` yourself when a backend has a link way.

```sh
npm install @yoyocontrol/screen-ui
```

ESM only, typed. Importing the package registers the two elements (its one side effect); `defineElements({ screen,
clipboard })` picks other tag names. `@yoyocontrol/screen-ui/headless` registers nothing and carries none of the views.

## Not yet

- A link that dies without a word (the computer gone, the network cut) is left after the session's 20 s idle timeout
  (or the stream's 15 s stall watchdog, whichever comes first: about 17 s in the end-to-end test), as on iOS; a
  closed session (`bye`) is left at once.
- iOS Safari shows the soft keyboard only from a tap: when a click focuses a text field there, a "Tap to type" pill
  brings it up.
