// The join page (`GET|POST /c/<code>`): a browser signs in through the IdP and back to that page only, sees which
// computer asks, and approves it with a form that carries its CSRF token. The link with the computer's own `o` needs
// no confirmation on the computer (the poll says `computerLink`); without it, as from the app, the computer confirms.
// `o`: this code's only, once, in time. The computer's expected account holds. No script, no framing, no device session.
import assert from "node:assert/strict";
import { after, afterEach, test } from "node:test";
import { JOIN_TTL_MS, POLL_INTERVAL_S } from "../src/service.js";
import { TestApple } from "../src/testing/apple.js";
import { appSignIn, bearer, confirm, enroll, get, harness, linkKey, post, stopAll, type Harness } from "../src/testing/harness.js";

afterEach(stopAll);
after(stopAll);

/** A browser: one cookie jar, its language, no redirects followed by itself. */
class Browser {
  readonly jar = new Map<string, string>();
  constructor(readonly h: Harness, readonly lang = "en-US,en;q=0.9") {}
  private take(r: Response) {
    for (const c of r.headers.getSetCookie()) {
      const kv = c.split(";")[0]!;
      const i = kv.indexOf("=");
      const name = kv.slice(0, i).trim();
      const value = kv.slice(i + 1).trim();
      if (!value || /max-age=0/i.test(c)) this.jar.delete(name);
      else this.jar.set(name, value);
    }
  }
  private headers(extra: Record<string, string> = {}) {
    const cookie = [...this.jar].map(([k, v]) => `${k}=${v}`).join("; ");
    return { "accept-language": this.lang, ...(cookie ? { cookie } : {}), ...extra };
  }
  async get(url: string) {
    const r = await fetch(url.startsWith("/") ? `${this.h.url}${url}` : url, { redirect: "manual", headers: this.headers() });
    this.take(r);
    return r;
  }
  async post(url: string, form: Record<string, string>, extra: Record<string, string> = { origin: this.h.url, "sec-fetch-site": "same-origin" }) {
    const r = await fetch(url.startsWith("/") ? `${this.h.url}${url}` : url, {
      method: "POST", redirect: "manual", headers: this.headers({ "content-type": "application/x-www-form-urlencoded", ...extra }), body: new URLSearchParams(form).toString(),
    });
    this.take(r);
    return r;
  }
  /** Opens `url`; not signed in: through the IdP (as `h.idp.user`) and back. → the last answer and every Location on the way. */
  async open(url: string) {
    const hops: string[] = [];
    let r = await this.get(url);
    while (r.status === 302 || r.status === 303) {
      const to = r.headers.get("location")!;
      hops.push(to);
      if (hops.length > 6) throw new Error("too many redirects");
      r = await this.get(to);
    }
    return { r, html: await r.text(), hops };
  }
  csrf(html: string) {
    return /name="csrf" value="([^"]+)"/.exec(html)?.[1] ?? "";
  }
}

const json = async (r: Response) => (await r.json()) as Record<string, any>;
const pollOf = async (h: Harness, deviceCode: string) => json(await post(`${h.url}/v1/computers/poll`, { device_code: deviceCode }));
type Enrolled = { device_code: string; user_code: string; qr: string; o: string; link: string };
async function enrolled(h: Harness, extra: Record<string, unknown> = {}) {
  const k = linkKey();
  const e = await enroll(h, k, { platform: "Windows", ...extra });
  assert.equal(e.status, 200);
  return { k, e: e.body as unknown as Enrolled, code: e.body.user_code.replace("-", "") };
}

test("the computer's own link: sign in through the IdP, back to the page, one button — joined without a confirmation on the computer", async () => {
  const h = await harness();
  const { k, e, code } = await enrolled(h);
  assert.match(e.o, /^[A-Za-z0-9_-]{43}$/);
  assert.equal(e.link, `${h.url}/c/${code}?o=${e.o}`);
  // (the QR is not the link: no `o` in it)
  assert.ok(!e.qr.includes(e.o));

  const b = new Browser(h);
  const first = await b.get(e.link);
  // not signed in: to the IdP, a cookie that binds the sign-in to this browser
  assert.equal(first.status, 302);
  assert.ok(first.headers.get("location")!.startsWith(h.idp.issuer));
  assert.ok(!first.headers.get("location")!.includes(e.o), "the link's secret does not go to the IdP");
  const bind = first.headers.getSetCookie()[0]!;
  assert.match(bind, /^yoyo_jl=.*HttpOnly; SameSite=Lax/);
  const atIdp = await b.get(first.headers.get("location")!);
  const back = await b.get(atIdp.headers.get("location")!);
  // back from the IdP: to this server's page of that code, and nowhere else
  assert.equal(back.status, 302);
  assert.equal(back.headers.get("location"), e.link);
  assert.ok(b.jar.has("yoyo_jp") && !b.jar.has("yoyo_jl"));

  const page = await b.get(e.link);
  assert.equal(page.status, 200);
  const html = await page.text();
  // what it shows: the computer, its platform, where it asked from, the account
  for (const s of ["Study PC", "Windows", "127.0.0.1", "Alice", "Join", code.slice(0, 4)]) assert.ok(html.includes(s), s);
  assert.ok(!html.includes("confirm once more"), "the link's page says nothing of a confirmation on the computer");
  // no script, not to be framed
  assert.ok(!/<script/i.test(html));
  const csp = page.headers.get("content-security-policy")!;
  assert.match(csp, /default-src 'none'/);
  assert.match(csp, /frame-ancestors 'none'/);
  assert.match(csp, /form-action 'self'/);
  assert.ok(!/script-src/.test(csp));
  assert.equal(page.headers.get("x-frame-options"), "DENY");
  assert.equal(page.headers.get("cache-control"), "no-store");

  // nothing approved by looking
  assert.equal((await pollOf(h, e.device_code)).error, "authorization_pending");
  const ok = await b.post(`/c/${code}`, { csrf: b.csrf(html), o: e.o });
  assert.equal(ok.status, 200);
  assert.match(await ok.text(), /joins your account within seconds/);
  // (the computer polls at its interval)
  await new Promise((r) => setTimeout(r, POLL_INTERVAL_S * 1000));
  const p = await pollOf(h, e.device_code);
  assert.equal(p.status, "approved");
  assert.equal(p.computerLink, true);
  assert.equal(p.claimant.idp.sub, "u-alice");
  assert.equal(p.claimant.by, "Browser");
  assert.equal((await confirm(h, k, e.device_code, p.claimant.account.id)).status, 200);

  // the page made no device and no device session: its cookie is no session at the API
  assert.equal(h.store.all("SELECT * FROM devices").length, 0);
  assert.equal(h.store.all("SELECT * FROM sessions").length, 0);
  assert.equal((await get(`${h.url}/v1/me`, { cookie: `yoyo_jp=${b.jar.get("yoyo_jp")}` })).status, 401);
  // reloaded: what happened, no second approval
  const again = await b.open(e.link);
  assert.equal(again.r.status, 200);
  assert.match(again.html, /is in your account/);
  // the logs carry neither the code, the link's secret nor the page's cookie
  for (const l of h.logs) for (const sec of [e.o, code, e.user_code, b.jar.get("yoyo_jp")!]) assert.ok(!l.includes(sec), `log line has a secret: ${l}`);
});

test("without the link's secret (the QR's /C/<code>, a code typed in): the same page, and the computer still confirms", async () => {
  const h = await harness();
  const { e, code } = await enrolled(h);
  const b = new Browser(h);
  const { r, html, hops } = await b.open(`/C/${code}`);
  assert.equal(r.status, 200);
  assert.equal(hops.at(-1), `${h.url}/c/${code}`);
  assert.match(html, /confirm once more on the computer/);
  assert.ok(!html.includes('name="o"'));
  const ok = await b.post(`/c/${code}`, { csrf: b.csrf(html) });
  assert.equal(ok.status, 200);
  assert.match(await ok.text(), /Confirm once on/);
  const p = await pollOf(h, e.device_code);
  assert.equal(p.status, "approved");
  assert.equal(p.computerLink, false);
});

test("the link's secret: wrong, another code's, or out of time — refused, the code stays pending", async () => {
  const h = await harness();
  const { e, code } = await enrolled(h);
  const other = await enrolled(h);
  const b = new Browser(h);
  const wrong = "A".repeat(43);
  // (signed in first, through the plain page)
  const { html } = await b.open(`/c/${code}`);
  const csrf = b.csrf(html);
  for (const o of [wrong, other.e.o, "short"]) {
    const page = await b.get(`/c/${code}?o=${o}`);
    assert.equal(page.status, 410, o);
    assert.match(await page.text(), /no longer works/);
    assert.equal((await b.post(`/c/${code}`, { csrf, o })).status, 410, o);
  }
  assert.equal((await pollOf(h, e.device_code)).error, "authorization_pending");

  // out of time: the secret is good for 10 minutes of the code, even if the code lived longer
  h.store.run("UPDATE enrollments SET expires_at = ? WHERE user_code = ?", Date.now() + 3_600_000, code);
  h.clock.t = Date.now() + JOIN_TTL_MS + 1_000;
  const { html: late } = await b.open(`/c/${code}`);
  assert.equal((await b.get(`/c/${code}?o=${e.o}`)).status, 410);
  assert.equal((await b.post(`/c/${code}`, { csrf: b.csrf(late), o: e.o })).status, 410);
  assert.equal(h.store.enrollmentOfCode(code)!.status, "pending");
  // and the code itself past its 10 minutes: no such code
  h.store.run("UPDATE enrollments SET expires_at = ? WHERE user_code = ?", Date.now(), code);
  assert.equal((await b.get(`/c/${code}?o=${e.o}`)).status, 404);
});

test("the link's secret is used once: another account after it sees nothing; a phone's approval first cannot be turned into a link's", async () => {
  const h = await harness();
  const { e, code } = await enrolled(h);
  const alice = new Browser(h);
  const { html } = await alice.open(e.link);
  assert.equal((await alice.post(`/c/${code}`, { csrf: alice.csrf(html), o: e.o })).status, 200);
  assert.equal(h.store.enrollmentOfCode(code)!.opener_hash, null);
  // the same post again (a double click, a replay): no second approval, the page says what happened
  const twice = await alice.post(`/c/${code}`, { csrf: alice.csrf(html), o: e.o });
  assert.equal(twice.status, 200);
  assert.match(await twice.text(), /joins your account within seconds/);
  // somebody else with the same link: no such code (for them)
  h.idp.user = { sub: "u-bob", name: "Bob" };
  const bob = new Browser(h);
  assert.equal((await bob.open(e.link)).r.status, 404);

  // a phone approves first (no secret: the computer will ask its person); the link after it changes nothing
  h.idp.user = { sub: "u-alice", name: "Alice" };
  const phone = await appSignIn(h);
  const n = await enrolled(h);
  assert.equal((await post(`${h.url}/v1/computers/approve`, { user_code: n.e.user_code }, bearer(phone.session))).status, 200);
  const late = await alice.post(`/c/${n.code}`, { csrf: alice.csrf(html), o: n.e.o });
  assert.equal(late.status, 200);
  assert.match(await late.text(), /Confirm once on/);
  assert.equal((await pollOf(h, n.e.device_code)).computerLink, false);
});

test("the computer's expected account (--expect): another account's approval on the page is refused, the right one's counts", async () => {
  const h = await harness();
  const { e, code } = await enrolled(h, { expect: { sub: "u-alice" } });
  h.idp.user = { sub: "u-bob", name: "Bob" };
  const bob = new Browser(h);
  const seen = await bob.open(e.link);
  assert.equal(seen.r.status, 403);
  assert.match(seen.html, /set up to join another account/);
  assert.ok(!seen.html.includes("<form"));
  // posting anyway (his own sign-in's token): refused
  const csrf = h.store.get<{ csrf: string }>("SELECT csrf FROM page_sessions")!.csrf;
  assert.equal((await bob.post(`/c/${code}`, { csrf, o: e.o })).status, 403);
  const en = h.store.enrollmentOfCode(code)!;
  assert.equal(en.status, "pending");
  assert.notEqual(en.opener_hash, null, "a refused approval does not use the secret up");

  h.idp.user = { sub: "u-alice", name: "Alice" };
  const alice = new Browser(h);
  const { html } = await alice.open(e.link);
  assert.equal((await alice.post(`/c/${code}`, { csrf: alice.csrf(html), o: e.o })).status, 200);
  const p = await pollOf(h, e.device_code);
  assert.equal(p.computerLink, true);
  assert.equal(p.claimant.idp.sub, "u-alice");
});

test("CSRF: a post without the page's token, with another one, or from another site is refused; without a sign-in it goes to sign in", async () => {
  const h = await harness();
  const { e, code } = await enrolled(h);
  // not signed in: a post is sent to sign in (back to this server's page of the code, and nowhere else)
  const anon = new Browser(h);
  const r = await anon.post(`/c/${code}`, { o: e.o });
  assert.equal(r.status, 303);
  assert.equal(r.headers.get("location"), `/c/${code}?o=${e.o}`);

  const b = new Browser(h);
  const { html } = await b.open(e.link);
  const csrf = b.csrf(html);
  assert.match(csrf, /^[A-Za-z0-9_-]{43}$/);
  assert.equal((await b.post(`/c/${code}`, { o: e.o })).status, 403);
  assert.equal((await b.post(`/c/${code}`, { csrf: "x".repeat(43), o: e.o })).status, 403);
  assert.equal((await b.post(`/c/${code}`, { csrf, o: e.o }, { origin: "https://evil.example.net" })).status, 403);
  assert.equal((await b.post(`/c/${code}`, { csrf, o: e.o }, { origin: "null" })).status, 403);
  assert.equal((await b.post(`/c/${code}`, { csrf, o: e.o }, { "sec-fetch-site": "cross-site" })).status, 403);
  // another sign-in's token is not this one's
  const other = new Browser(h);
  const { html: theirs } = await other.open(`/c/${code}`);
  assert.equal((await b.post(`/c/${code}`, { csrf: other.csrf(theirs), o: e.o })).status, 403);
  assert.equal(h.store.enrollmentOfCode(code)!.status, "pending");
  // the right one
  assert.equal((await b.post(`/c/${code}`, { csrf, o: e.o })).status, 200);
});

test("the sign-in goes back only to /c/<code> on this server: in the same browser, whatever else the link carried", async () => {
  const h = await harness();
  const { e, code } = await enrolled(h);
  // another browser's callback (a link somebody sends): no sign-in
  const starter = new Browser(h);
  const toIdp = (await starter.get(e.link)).headers.get("location")!;
  const callback = (await starter.get(toIdp)).headers.get("location")!;
  const victim = new Browser(h);
  const r = await victim.get(callback);
  assert.equal(r.status, 400);
  assert.ok(!victim.jar.has("yoyo_jp"));
  // whatever else is in the link, back to the page of the code
  const b = new Browser(h);
  const { hops } = await b.open(`/c/${code}?o=${e.o}&next=${encodeURIComponent("https://evil.example.net/")}&redirect_uri=https://evil.example.net/`);
  assert.equal(hops.at(-1), e.link);
  for (const to of hops) assert.ok(to.startsWith(h.idp.issuer) || to.startsWith(`${h.url}/`), to);
  // not a code: nothing at all
  for (const path of [`/c/${encodeURIComponent("//evil.example.net")}`, "/c/evil.example.net", "/c/BCDFGHJ", `/c/${code}/x`]) assert.equal((await b.get(path)).status, 404, path);
});

test("the page in Chinese for a zh browser; a server without an IdP sends to the app", async () => {
  const h = await harness();
  const { e } = await enrolled(h);
  const zh = new Browser(h, "zh-CN,zh;q=0.9,en;q=0.5");
  const { r, html } = await zh.open(e.link);
  assert.equal(r.status, 200);
  assert.match(html, /<html lang="zh-CN">/);
  assert.match(html, /把「<b>Study PC<\/b>」（Windows，刚才从 127\.0\.0\.1 发起）加入你的账号「<b>Alice<\/b>」？/);
  assert.match(html, /<button type="submit">加入<\/button>/);

  const bare = await harness({ oidc: false, apple: new TestApple(), env: { ACCOUNT_APPLE_AUDIENCES: "com.example.app", ACCOUNT_OPEN: "1" } });
  const n = await enrolled(bare);
  const page = await new Browser(bare).get(n.e.link);
  assert.equal(page.status, 200);
  assert.match(await page.text(), /signs in from its apps only/);
});

test("the page escapes what the computer says of itself", async () => {
  const h = await harness();
  const { e } = await enrolled(h, { name: `<img src=x onerror=alert(1)>"PC`, platform: "<b>OS</b>" });
  const { html } = await new Browser(h).open(e.link);
  assert.ok(!html.includes("<img"));
  assert.ok(!html.includes("<b>OS</b>"));
  assert.ok(html.includes("&#60;img src=x onerror=alert(1)&#62;&#34;PC"));
});
