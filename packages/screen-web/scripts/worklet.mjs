// After tsc: the audio worklet as a file of its own in dist/ (`timed-ring.worklet.js`). audio.ts loads it from beside
// its module, so a page whose policy allows script from its own origin only (no `blob:`) still gets the sound.
import { writeFileSync } from "node:fs";

const { AUDIO_WORKLET_SOURCE } = await import(new URL("../dist/audio.js", import.meta.url).href);
writeFileSync(new URL("../dist/timed-ring.worklet.js", import.meta.url), AUDIO_WORKLET_SOURCE.trimStart());
