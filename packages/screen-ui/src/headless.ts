// @yoyocontrol/screen-ui/headless: a computer's screen without any UI — YoyoScreenSession (status, control, sound,
// displays, clipboard, input), ScreenPicture (the picture and its pointer in a host's box), PictureInput and KeyInput
// (input on the picture and from a text field, nothing drawn), the trackpad's gestures and the other pure models. No
// custom elements are registered and nothing is styled: every control, word and colour is the host's.
export * from "./contracts.js";
export * from "./screen-session.js";
export * from "./picture.js";
export * from "./picture-input.js";
export * from "./key-input.js";
export * from "./gestures.js";
export * from "./trackpad.js";
export * from "./viewer.js";
export * from "./clipboard-model.js";
export * from "./connector.js";
export * from "./preview.js";
export * from "./wake.js";
export { ScreenMedia, ScreenSession, soundBadge, storedVolume, startsByItself, pageHadGesture, VIDEO_MAX_WIDTH, type SessionCallbacks, type SessionOptions } from "./session.js";
export { Drop, DropMotion, dropRho, shapeRho, shapeSource, type DropShape } from "./drop.js";
