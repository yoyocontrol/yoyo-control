import { clientCertificate, indexedDbCertificateStore } from "@yoyocontrol/link-web";
import { deviceName } from "@yoyocontrol/screen-web";
import { DirectBackend } from "./backend.js";
import { admitWith, MacConnection } from "./connection.js";
import { DirectError } from "./errors.js";
import { DEFAULT_ICE_SERVERS, DEFAULT_SIGNALS } from "./signal.js";
import { browserStore } from "./store.js";
/**
 * Yoyo Control in a browser: the paired Macs (kept in the store), pairing from a Mac's web pairing link, and one
 * `DirectBackend` per Mac for the pages (`<yoyo-screen>`, `<yoyo-clipboard>`, `ScreenPreview`). The link (WebRTC
 * signaled through the relay, the Mac's identity pinned) is the only way to a Mac: a browser can't pin the Mac's TLS
 * listener, so there is no HTTP fallback.
 */
export class DirectWeb {
    options;
    store;
    identityPromise = null;
    backends = new Map();
    constructor(options) {
        this.options = options;
        this.store = options.store ?? browserStore();
    }
    /** The paired Macs, oldest first. */
    macs() {
        return this.store.macs();
    }
    /** This browser's device id (made the first time) and DTLS certificate (link-web's `clientCertificate`: kept in the
     *  certificate store, a new one a day before it expires — the Macs then need pairing again). */
    identity() {
        this.identityPromise ??= this.loadIdentity().catch((e) => {
            this.identityPromise = null;
            throw e;
        });
        return this.identityPromise;
    }
    async loadIdentity() {
        if (!this.options.certificateStore && typeof RTCPeerConnection === "undefined")
            throw new DirectError("unsupported", "this browser has no WebRTC");
        const certificates = this.options.certificateStore ?? indexedDbCertificateStore();
        const kept = await this.store.identity();
        const deviceId = kept?.deviceId ?? crypto.randomUUID();
        if (kept?.certificate) {
            // an earlier build kept the certificate itself: it moves to the certificate store (unless that has one), so the tokens the
            // Macs bound to it keep working
            if (!(await certificates.load()))
                await certificates.save(kept.certificate);
            await this.store.saveIdentity({ deviceId });
        }
        else if (!kept) {
            await this.store.saveIdentity({ deviceId });
        }
        return { deviceId, certificate: await clientCertificate(certificates) };
    }
    async settings() {
        const o = this.options;
        return {
            identity: await this.identity(),
            deviceName: o.deviceName ?? deviceName(typeof navigator === "undefined" ? "" : navigator.userAgent),
            app: o.app,
            iceServers: o.iceServers ?? DEFAULT_ICE_SERVERS,
            signals: o.signals ?? DEFAULT_SIGNALS,
            ...(o.turn === false ? { turn: false } : {}),
            ...(o.timeoutMs ? { timeoutMs: o.timeoutMs } : {}),
            ...(o.dial ? { dial: o.dial } : {}),
            ...(o.fetch ? { fetch: o.fetch } : {}),
            ...(o.messages ? { messages: o.messages } : {}),
            ...(o.ticket ? { ticket: o.ticket } : {}),
        };
    }
    /**
     * Pairs with the Mac of `link` over the link itself (`hello.credential = "Pair <code>"`): the Mac checks the code as a
     * phone's, binds the new token to this browser's certificate and returns it in `welcome.principal`. The
     * Mac is saved and returned. Rejects with a `DirectError`: `pairing` (the code was refused), `offline`,
     * `unreachable`, `busy` (too many paired devices, too many tries), `verification`, `unsupported`.
     */
    async pair(link) {
        const settings = await this.settings();
        const relay = this.options.relay;
        if (!relay)
            throw new Error("DirectWeb: no signaling server to pair through (options.relay); none is built in");
        const { token, principal: p, server } = await admitWith(settings, { fingerprint: link.fingerprint, relay }, `Pair ${link.code}`, true);
        return this.keep({
            id: (typeof p.server?.id === "string" && p.server.id) || server.id || link.serverId,
            name: (typeof p.server?.name === "string" && p.server.name) || server.name || link.name,
            fingerprint: link.fingerprint,
            token,
            relay,
            pairedAt: Date.now(),
            platform: server.platform || null,
        });
    }
    /**
     * Lets this browser into a computer of the account it is signed in to, without pairing: `ticket` (one use, two
     * minutes, from the account server) goes in the hello (`Ticket <ticket>`, docs/ACCOUNT.md「设备进电脑」), the
     * computer hands out a token bound to this browser as a pairing does, and the computer is kept with its Link id
     * (`PairedMac.account`: when the token runs out, `options.ticket` gets a new one). `computer`: what the account's
     * list says of it — its server id, name, identity fingerprint (pinned), Link id; `signal`: the signaling server it
     * waits at (default `options.relay`). Rejects with a `DirectError` as `pair` does (`unpaired`: the ticket refused).
     */
    async admit(computer, ticket) {
        const settings = await this.settings();
        const relay = computer.signal || this.options.relay;
        if (!relay)
            throw new Error("DirectWeb: no signaling server to reach the computer through (options.relay); none is built in");
        const { token, principal: p, server } = await admitWith(settings, { fingerprint: computer.fingerprint, relay }, `Ticket ${ticket}`, false);
        return this.keep({
            id: (typeof p.server?.id === "string" && p.server.id) || server.id || computer.id,
            name: (typeof p.server?.name === "string" && p.server.name) || server.name || computer.name,
            fingerprint: computer.fingerprint,
            token,
            relay,
            pairedAt: Date.now(),
            platform: server.platform || null,
            account: computer.linkId,
        });
    }
    /** A computer just let in: kept (its old session, if any, ends). */
    async keep(mac) {
        this.backends.get(mac.id)?.close();
        this.backends.delete(mac.id);
        await this.store.saveMac(mac);
        return mac;
    }
    /** Forgets the Mac here (its session ends). The Mac keeps listing this browser until it is removed there. */
    async forget(id) {
        this.disconnect(id);
        await this.store.removeMac(id);
    }
    /** The pages' backend for `mac` (one per Mac, shared by its pages: one session). `onUnpaired`: the Mac stopped
     *  knowing this browser. */
    async backend(mac, onUnpaired) {
        const kept = this.backends.get(mac.id);
        if (kept)
            return kept;
        const connection = new MacConnection(mac, await this.settings(), (m) => void this.store.saveMac(m));
        const b = new DirectBackend(mac, connection, {
            onUnpaired: () => {
                this.disconnect(mac.id);
                onUnpaired?.();
            },
            ...(this.options.screenLink ? { screenLink: this.options.screenLink } : {}),
        });
        const raced = this.backends.get(mac.id);
        if (raced) {
            b.close();
            return raced;
        }
        this.backends.set(mac.id, b);
        return b;
    }
    /** Ends the Mac's session and its events reader (a later `backend()` makes new ones). */
    disconnect(id) {
        this.backends.get(id)?.close();
        this.backends.delete(id);
    }
    /** Ends every session. */
    close() {
        for (const id of [...this.backends.keys()])
            this.disconnect(id);
    }
}
