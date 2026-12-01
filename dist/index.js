// @yoyocontrol/remote: the parts of Yoyo Control's remote access a server needs beside its uu Link listener — the
// identity key phones pin, this host's addresses, the home router's port mapping (with overrides for a container) — and
// the account statement (docs/ACCOUNT.md). Each piece is its own entry too, for a caller that needs only it:
// `@yoyocontrol/remote/identity`, `/addresses`, `/portmap`, and the two that are only entries: the signaling client
// (`/signal`) and the standard pairing (`/devices`).
export * from "./identity.js";
export * from "./addresses.js";
export * from "./portmap.js";
export * from "./account.js";
