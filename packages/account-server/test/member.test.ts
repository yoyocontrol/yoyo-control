// The computer's half (@yoyocontrol/account AccountMember) against this server: joining with a join key, a ticket
// taken once, a removed device out within the list's wait, what the account lends, leaving — in a namespace of its
// own, and refused by a computer of another namespace; joining with a code — approved on the join page through the
// computer's own link (confirmed by itself) or by a phone (waits for the person there), the expected account holding.
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { AccountMember, TicketError, type AccountServices, type ComputerSelf } from "@yoyocontrol/account";
import { appSignIn, bearer, harness, linkKey, post, stopAll, type Harness, type LinkKey } from "../src/testing/harness.js";

const dirs: string[] = [];
const members: AccountMember[] = [];
after(async () => {
  for (const m of members.splice(0)) m.stop();
  await stopAll();
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

function member(h: Harness, k: LinkKey, o: { namespace?: string; validServices?: (s: AccountServices, server: string) => AccountServices } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "account-member-"));
  dirs.push(dir);
  const self: ComputerSelf = { linkId: k.id, name: "Study PC", relays: [], direct: [], origins: [] };
  const logs: string[] = [];
  const m = new AccountMember({
    file: join(dir, "account.json"),
    self: () => self,
    sign: (id, text) => (id === k.id ? k.sign(text) : null),
    log: (l) => logs.push(l),
    timing: { waitS: 1, retryMinMs: 50, retryMaxMs: 200 },
    ...(o.namespace ? { namespace: o.namespace } : {}),
    ...(o.validServices ? { validServices: o.validServices } : {}),
  });
  members.push(m);
  return { m, dir, logs, file: join(dir, "account.json") };
}

async function until(what: string, ok: () => boolean, ms = 5_000) {
  const end = Date.now() + ms;
  while (!ok()) {
    if (Date.now() > end) throw new Error(`timed out: ${what}`);
    await new Promise((r) => setTimeout(r, 20));
  }
}

/** A browser that opens `url` (the join page), signs in through the IdP as `h.idp.user`, and presses the button. → the
 *  last page's status. */
async function approveInBrowser(h: Harness, url: string): Promise<number> {
  const jar = new Map<string, string>();
  const go = async (u: string, init: RequestInit = {}) => {
    const cookie = [...jar].map(([k, v]) => `${k}=${v}`).join("; ");
    const r = await fetch(u.startsWith("/") ? `${h.url}${u}` : u, { ...init, redirect: "manual", headers: { ...(init.headers as Record<string, string>), ...(cookie ? { cookie } : {}) } });
    for (const c of r.headers.getSetCookie()) {
      const [kv] = c.split(";");
      const i = kv!.indexOf("=");
      if (kv!.slice(i + 1)) jar.set(kv!.slice(0, i), kv!.slice(i + 1));
      else jar.delete(kv!.slice(0, i));
    }
    return r;
  };
  let r = await go(url);
  while (r.status === 302) r = await go(r.headers.get("location")!);
  const html = await r.text();
  const form = /<form method="post" action="([^"]+)">/.exec(html);
  if (!form) return r.status;
  const fields = Object.fromEntries([...html.matchAll(/<input type="hidden" name="(\w+)" value="([^"]*)">/g)].map((m) => [m[1]!, m[2]!]));
  return (await go(form[1]!, { method: "POST", headers: { "content-type": "application/x-www-form-urlencoded", origin: h.url }, body: new URLSearchParams(fields).toString() })).status;
}

async function ticketFor(h: Harness, session: string, k: LinkKey): Promise<string> {
  const r = await post(`${h.url}/v1/tickets`, { computer: k.id }, bearer(session));
  assert.equal(r.status, 200);
  return ((await r.json()) as { ticket: string }).ticket;
}

test("a computer joins with a join key, takes a ticket once, drops a removed device, is lent services, and leaves", async () => {
  const h = await harness({ env: { ACCOUNT_NAMESPACE: "acme", ACCOUNT_RELAY_URL: "https://relay.example.com", ACCOUNT_RELAY_TOKEN: "relay-token-0123456789", ACCOUNT_PUSH_URL: "https://push.example.com" } });
  const phone = await appSignIn(h);
  const key = h.store.createJoinKey(phone.account.id, 1, Date.now() + 3600_000, Date.now());
  assert.match(key, /^acme_jk_/);
  const k = linkKey();
  const { m, file } = member(h, k, { namespace: "acme" });

  const rec = await m.joinWithKey(h.url, key);
  assert.equal(rec.account.id, phone.account.id);
  assert.equal(statSync(file).mode & 0o777, 0o600);
  m.start();

  // the ticket: taken once (after the first list), never twice
  const t = await ticketFor(h, phone.session, k);
  const claims = await m.redeem(t);
  assert.equal(claims.sub, phone.account.id);
  assert.equal(claims.dev.id, phone.device.id);
  await assert.rejects(m.redeem(t), (e: TicketError) => e.code === "replayed");
  const token = { acc: claims.sub, dev: claims.dev.id, tat: claims.iat, sx: claims.sx! };
  assert.ok(m.ticketValid(token));

  // what the account lends: the relay as it is, a push token of this computer's own (its `aud` in the namespace)
  await until("services", () => !!m.services()?.push);
  const lent = m.services()!;
  assert.deepEqual(lent.relay, { url: "https://relay.example.com", token: "relay-token-0123456789" });
  assert.equal(lent.push!.url, "https://push.example.com");
  assert.equal(JSON.parse(Buffer.from(String(lent.push!.token).split(".")[1]!, "base64url").toString()).aud, "acme-push");

  // the device removed at the server: out here within the list's wait
  assert.equal((await fetch(`${h.url}/v1/devices/${phone.device.id}`, { method: "DELETE", headers: bearer(phone.session) })).status, 200);
  await until("revocation", () => !m.ticketValid(token));

  // leaving: the file goes, nothing counts
  assert.equal(await m.leave(), true);
  assert.equal(m.current(), null);
  assert.equal(m.services(), null);
  assert.throws(() => readFileSync(file));
});

test("a computer of another namespace cannot join: its join key and its signed requests are not this server's", async () => {
  const h = await harness({ env: { ACCOUNT_NAMESPACE: "acme" } });
  const phone = await appSignIn(h);
  const key = h.store.createJoinKey(phone.account.id, 1, Date.now() + 3600_000, Date.now());
  const { m } = member(h, linkKey());
  await assert.rejects(m.joinWithKey(h.url, key), /not a join key/);
  // the same key's shape in the computer's namespace: the server refuses it
  await assert.rejects(m.joinWithKey(h.url, key.replace(/^acme_/, "yoyo_")));
});

test("a caller's own rules for what is lent run on top of the library's", async () => {
  const h = await harness({ env: { ACCOUNT_RELAY_URL: "https://relay.example.com", ACCOUNT_RELAY_TOKEN: "relay-token-0123456789", ACCOUNT_PUSH_URL: "https://push.example.com" } });
  const phone = await appSignIn(h);
  const k = linkKey();
  const { m } = member(h, k, {
    // (this one takes no push relay)
    validServices: (s) => {
      const { push: _push, ...rest } = s;
      return rest;
    },
  });
  await m.joinWithKey(h.url, h.store.createJoinKey(phone.account.id, 1, Date.now() + 3600_000, Date.now()));
  m.start();
  await until("services", () => !!m.services()?.relay);
  assert.deepEqual(Object.keys(m.services()!), ["relay"]);
});

test("a join through the computer's own link: approved in a browser, confirmed by itself; the link is not in its status", async () => {
  const h = await harness();
  const k = linkKey();
  const { m, logs } = member(h, k);
  const started = await m.startJoin(h.url);
  assert.ok(started.link?.startsWith(`${h.url}/c/${started.userCode.replace("-", "")}?o=`));
  assert.ok(!JSON.stringify(m.status()).includes(started.link!), "status() does not carry the link");
  assert.equal(await approveInBrowser(h, started.link!), 200);
  await until("joined", () => m.current() !== null, 8_000);
  assert.equal(m.current()!.account.name, "Alice");
  assert.equal(m.status().pending, null);
  assert.ok(logs.some((l) => l.includes("through this computer's own link")));
  // and the server's page said which platform it runs
  const os = { darwin: "macOS", win32: "Windows", linux: "Linux" }[process.platform as string] ?? process.platform;
  assert.equal(h.store.all<{ platform: string }>("SELECT platform FROM enrollments")[0]!.platform, os);
});

test("a join by the QR (no link): a phone's approval, or the page without the link's secret, waits for the person at the computer", async () => {
  const h = await harness();
  const phone = await appSignIn(h);
  const { m } = member(h, linkKey());
  const started = await m.startJoin(h.url);
  assert.equal((await post(`${h.url}/v1/computers/approve`, { user_code: started.userCode }, bearer(phone.session))).status, 200);
  await until("approved", () => m.status().pending?.state === "approved", 8_000);
  await new Promise((r) => setTimeout(r, 2_500));
  assert.equal(m.current(), null, "not confirmed by itself");
  assert.equal(m.status().pending!.computerLink, undefined);
  await m.confirmJoin();
  assert.equal(m.current()!.account.id, phone.account.id);

  // the page opened without `o` (the QR's address in a browser): the same
  const n = member(h, linkKey());
  const s2 = await n.m.startJoin(h.url);
  assert.equal(await approveInBrowser(h, s2.link!.split("?")[0]!), 200);
  await until("approved", () => n.m.status().pending?.state === "approved", 8_000);
  await new Promise((r) => setTimeout(r, 2_500));
  assert.equal(n.m.current(), null);
});

test("a join through the link with an expected account: another account's approval is refused, the expected one's joins", async () => {
  const h = await harness();
  const { m } = member(h, linkKey());
  const started = await m.startJoin(h.url, { sub: "u-alice" });
  h.idp.user = { sub: "u-bob", name: "Bob" };
  assert.equal(await approveInBrowser(h, started.link!), 403);
  await new Promise((r) => setTimeout(r, 2_500));
  assert.equal(m.status().pending!.state, "waiting");
  h.idp.user = { sub: "u-alice", name: "Alice" };
  assert.equal(await approveInBrowser(h, started.link!), 200);
  await until("joined", () => m.current() !== null, 8_000);
  assert.equal(m.current()!.account.name, "Alice");
});
