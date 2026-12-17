// The account server's settings (docs/ACCOUNT-LIB.md), from the environment. Three of them say which IdP:
// ACCOUNT_OIDC_ISSUER, ACCOUNT_OIDC_CLIENT_ID, ACCOUNT_OIDC_CLIENT_SECRET (or _FILE); an app's native Sign in with Apple
// (ACCOUNT_APPLE_AUDIENCES) is another way in, beside it or instead of it. Everything else has a default
// except the server's own public origin. Pure: main.ts reads the environment and the secret file and hands them here.
// A program that embeds the server builds an AccountConfig itself instead (its `services` are any it lends).
import { Wire } from "@yoyocontrol/account";
import { APPLE_ISSUER, type AppleClient } from "./apple.js";
import { sesMailer, type Mailer } from "./mail.js";

/**
 * One thing this server lends the computers of its accounts (GET /v1/computer/services), under `name` there. `fixed`:
 * the same fields for every computer (`value()` now: an origin `url` and short strings — a relay's token, a key; null
 * while there is none). `token`: an origin and a service token of each computer's own (`aud` = `wire.service(service)`,
 * a day long: the service checks it with this server's keys, @yoyocontrol/account `ServiceKeys`).
 */
export type ServiceSpec =
  | { name: string; kind: "fixed"; value: () => ({ url: string } & Record<string, string>) | null }
  | { name: string; kind: "token"; url: string; service: string };

export const GOOGLE_ISSUER = "https://accounts.google.com";
/** The two ways Google writes `iss` in an id_token (its OpenID docs: both occur). */
export const GOOGLE_ISSUERS = [GOOGLE_ISSUER, "accounts.google.com"];

/**
 * IdPs anyone can sign up at: the account server refuses to start against one unless ACCOUNT_ALLOW narrows who may
 * sign in, or ACCOUNT_OPEN=1 says that anyone with an account there may (and then gets an account here). Matched on
 * the issuer's host (and path, for the multi-tenant Microsoft endpoints). Not exhaustive: a self-hosted IdP with
 * self-registration turned on is just as open, and only its admin knows.
 */
export const OPEN_ISSUERS: RegExp[] = [
  /^https:\/\/accounts\.google\.com$/,
  /^https:\/\/appleid\.apple\.com$/,
  /^https:\/\/login\.microsoftonline\.com\/(common|consumers|organizations|9188040d-6c67-4c5b-b112-36a304b66dad)(\/v2\.0)?$/,
  /^https:\/\/login\.live\.com$/,
  /^https:\/\/gitlab\.com$/,
];

export interface Allow {
  /** Exact `sub` values. */
  subs: Set<string>;
  /** `@example.com` entries, lower case without the `@`: Google's `hd`, else a verified email's domain. */
  domains: string[];
}

/** An app's native Sign in with Apple (POST /v1/auth/apple): its identity token goes straight to this server. */
export interface AppleSignIn {
  /** The apps' bundle ids (the token's `aud` is one of them). */
  audiences: string[];
  /** The Sign in with Apple key: with it, an account deleted from the app has its Apple grant revoked (Apple's rule);
   *  without it nothing is revoked. Its `clientId` is the first audience. */
  client: AppleClient | null;
}

/** App Store subscriptions (POST /v1/entitlements/appstore): an app's StoreKit 2 transactions of these products. */
export interface AppStoreEntitlements {
  bundleId: string;
  products: string[];
}

export interface AccountConfig {
  /** The OpenID Connect provider's issuer; without one (an app's native Sign in with Apple alone), Apple's. */
  issuer: string;
  /** Whether an OpenID Connect provider is set up (GET /v1/signin; false: only the native sign-ins). */
  oidc: boolean;
  clientId: string;
  clientSecret: string;
  /** The OpenID Connect provider is Apple (a web page's Sign in with Apple, `clientId` its Services ID) and no secret
   *  was given: the client secret is signed here with the Sign in with Apple key (ACCOUNT_APPLE_TEAM_ID / _KEY_ID /
   *  _KEY), each time. */
  appleSecret: AppleClient | null;
  /** The account server's public origin, https://account.example.com (no path). */
  publicUrl: string;
  allow: Allow | null;
  /** ACCOUNT_OPEN=1: an open IdP without an allow-list, on purpose. */
  open: boolean;
  /** ACCOUNT_IDP_RECHECK=1: each device session's IdP refresh token is used once an hour to ask whether its sign-in
   *  still stands. Off by default. */
  recheck: boolean;
  /** Where the app may be sent back with a sign-in code (exact URLs; custom schemes allowed). The server's own
   *  `<publicUrl>/v1/app-return` is always allowed (iOS's `.https(host:path:)` callback). */
  appRedirects: string[];
  /** Where a hosted web client may be sent back (exact https URLs). Their origins may call the API (CORS). */
  webRedirects: string[];
  /** `TEAMID.bundle.id` entries for /.well-known/apple-app-site-association (webcredentials); none = not served. */
  appleAppIds: string[];
  /** What clients show for the IdP ("Example ID"); default its host. */
  idpName: string;
  /** What clients show for this server; default its host. */
  serverName: string;
  dataDir: string;
  host: string;
  port: number;
  /** Requests from loopback are the TLS front's: the client is its last X-Forwarded-For. */
  trustProxy: boolean;
  /** The wire names' namespace (ACCOUNT_NAMESPACE, default "yoyo"): the computers and services must use the same one. */
  wire: Wire;
  /** What the accounts' computers are lent, in this order (none: an empty list). From the environment: `relay`
   *  (ACCOUNT_RELAY_URL + ACCOUNT_RELAY_TOKEN or _FILE, read again when the file changes), `push` (ACCOUNT_PUSH_URL),
   *  `speech` (ACCOUNT_SPEECH_URL), `signal` (ACCOUNT_SIGNAL_URL + ACCOUNT_SIGNAL_KEY or _FILE: with the relay only,
   *  never its token), `web` (the first of ACCOUNT_WEB_REDIRECTS' origin) and any other service that takes this
   *  server's tokens (ACCOUNT_TOKEN_SERVICES: `name=https://origin`, comma-separated; audience `<ns>-<name>`). */
  services: ServiceSpec[];
  /** ACCOUNT_APPLE_AUDIENCES (+ ACCOUNT_APPLE_TEAM_ID, ACCOUNT_APPLE_KEY_ID, ACCOUNT_APPLE_KEY or _FILE): null = off. */
  apple: AppleSignIn | null;
  /** ACCOUNT_APPSTORE_BUNDLE_ID + ACCOUNT_APPSTORE_PRODUCTS: null = off. */
  appstore: AppStoreEntitlements | null;
  /** Email and password (`POST /v1/auth/password…`, docs/ACCOUNT-LIB.md「邮箱和密码」): who mails the codes. null or
   *  absent = off. From the environment: ACCOUNT_PASSWORD=1 with ACCOUNT_MAIL_FROM and Amazon SES's
   *  ACCOUNT_SES_REGION + ACCOUNT_SES_ACCESS_KEY_ID + ACCOUNT_SES_SECRET_ACCESS_KEY. */
  password?: PasswordSignIn | null;
}

/** Email and password sign-in: the codes of a sign-up and a reset go out through `mailer`. */
export interface PasswordSignIn {
  mailer: Mailer;
}

export class ConfigError extends Error {}

const isLocalHost = (h: string) => h === "localhost" || h === "127.0.0.1" || h === "[::1]" || h.endsWith(".localhost");

/** An https URL (http only for a loopback host: tests and local runs), without a trailing slash. */
function httpsUrl(name: string, v: string, opts: { path?: boolean } = {}): string {
  let u: URL;
  try {
    u = new URL(v);
  } catch {
    throw new ConfigError(`${name} is a URL, not ${JSON.stringify(v)}`);
  }
  if (u.protocol !== "https:" && !(u.protocol === "http:" && isLocalHost(u.hostname))) throw new ConfigError(`${name} must be https (http only on localhost)`);
  if (u.search || u.hash || u.username || u.password) throw new ConfigError(`${name} has no query, fragment or credentials`);
  if (!opts.path && u.pathname !== "/") throw new ConfigError(`${name} is an origin (no path): ${v}`);
  return opts.path ? `${u.origin}${u.pathname.replace(/\/$/, "")}` : u.origin;
}

/** An issuer as it is compared: no trailing slash; Google's bare form written as its URL. */
export function normalizeIssuer(iss: string): string {
  const t = iss.trim().replace(/\/+$/, "");
  return t === "accounts.google.com" ? GOOGLE_ISSUER : t;
}

export const isGoogle = (issuer: string) => normalizeIssuer(issuer) === GOOGLE_ISSUER;

export function parseAllow(v: string | undefined): Allow | null {
  const items = (v ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  if (!items.length) return null;
  const subs = new Set<string>();
  const domains: string[] = [];
  for (const i of items) {
    if (i.startsWith("@")) {
      const d = i.slice(1).toLowerCase();
      if (!/^[a-z0-9-]+(\.[a-z0-9-]+)+$/.test(d)) throw new ConfigError(`ACCOUNT_ALLOW: ${i} is not @<domain>`);
      domains.push(d);
    } else subs.add(i);
  }
  return { subs, domains };
}

/** Whether these (verified) id_token claims may sign in. */
export function allowed(allow: Allow | null, issuer: string, claims: { sub: string; email?: unknown; email_verified?: unknown; hd?: unknown }): boolean {
  if (!allow) return true;
  if (allow.subs.has(claims.sub)) return true;
  if (!allow.domains.length) return false;
  if (isGoogle(issuer)) {
    // Google: the Workspace domain is `hd`; a gmail.com address with a custom domain's alias is not that domain
    return typeof claims.hd === "string" && allow.domains.includes(claims.hd.toLowerCase());
  }
  if (claims.email_verified !== true || typeof claims.email !== "string") return false;
  const at = claims.email.lastIndexOf("@");
  return at > 0 && allow.domains.includes(claims.email.slice(at + 1).toLowerCase());
}

/** Why this configuration must not start (an open IdP nobody narrowed), or null. */
export function opennessProblem(cfg: Pick<AccountConfig, "issuer" | "allow" | "open"> & { apple?: AppleSignIn | null }): string | null {
  if (cfg.allow || cfg.open) return null;
  const issuer = cfg.apple ? APPLE_ISSUER : cfg.issuer;
  if (!OPEN_ISSUERS.some((re) => re.test(normalizeIssuer(cfg.issuer)) || re.test(issuer))) return null;
  return `${cfg.apple ? "Sign in with Apple" : cfg.issuer} lets anyone sign in: set ACCOUNT_ALLOW (subs, or @domain) or, if anyone with an account there may have one here, ACCOUNT_OPEN=1`;
}

/** An https origin and nothing after it (http for a loopback host: tests). */
function originOf(name: string, v: string): string {
  const u = httpsUrl(name, v);
  if (new URL(u).origin !== u) throw new ConfigError(`${name} is an origin: https://host[:port], nothing after it`);
  return u;
}

const BUNDLE_RE = /^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/;

/** The native Sign in with Apple settings: the audiences, and (all three, or none) the key to revoke grants with. */
function appleFromEnv(env: Record<string, string | undefined>, list: (k: string) => string[], keyFromFile?: string): AppleSignIn | null {
  const audiences = list("ACCOUNT_APPLE_AUDIENCES");
  const teamId = env.ACCOUNT_APPLE_TEAM_ID?.trim() ?? "";
  const keyId = env.ACCOUNT_APPLE_KEY_ID?.trim() ?? "";
  let key = env.ACCOUNT_APPLE_KEY?.trim() || keyFromFile?.trim() || "";
  if (!audiences.length) {
    if (teamId || keyId || key) throw new ConfigError("ACCOUNT_APPLE_TEAM_ID / _KEY_ID / _KEY without ACCOUNT_APPLE_AUDIENCES");
    return null;
  }
  for (const a of audiences) if (!BUNDLE_RE.test(a)) throw new ConfigError(`ACCOUNT_APPLE_AUDIENCES: ${a} is not a bundle id`);
  if (!teamId && !keyId && !key) return { audiences, client: null };
  if (!/^[A-Z0-9]{10}$/.test(teamId) || !/^[A-Z0-9]{10}$/.test(keyId) || !key) throw new ConfigError("ACCOUNT_APPLE_TEAM_ID, ACCOUNT_APPLE_KEY_ID (10 of A-Z 0-9 each) and ACCOUNT_APPLE_KEY (or _FILE) go together");
  // (the .p8 as it was downloaded, or that file's base64)
  if (!key.includes("-----BEGIN")) key = Buffer.from(key, "base64").toString("utf8");
  if (!key.includes("-----BEGIN PRIVATE KEY-----")) throw new ConfigError("ACCOUNT_APPLE_KEY is the .p8 (PEM, or its base64)");
  return { audiences, client: { teamId, keyId, clientId: audiences[0]!, privateKey: key } };
}

function passwordFromEnv(env: Record<string, string | undefined>, flag: (k: string) => boolean): PasswordSignIn | null {
  if (!flag("ACCOUNT_PASSWORD")) return null;
  const from = env.ACCOUNT_MAIL_FROM?.trim() ?? "";
  const region = env.ACCOUNT_SES_REGION?.trim() ?? "";
  const accessKeyId = env.ACCOUNT_SES_ACCESS_KEY_ID?.trim() ?? "";
  const secretAccessKey = env.ACCOUNT_SES_SECRET_ACCESS_KEY?.trim() ?? "";
  if (!from || !/@/.test(from)) throw new ConfigError("ACCOUNT_PASSWORD=1 mails codes: ACCOUNT_MAIL_FROM (\"Name <no-reply@example.com>\") is needed");
  if (!region || !accessKeyId || !secretAccessKey) throw new ConfigError("ACCOUNT_PASSWORD=1 mails through Amazon SES: ACCOUNT_SES_REGION, ACCOUNT_SES_ACCESS_KEY_ID and ACCOUNT_SES_SECRET_ACCESS_KEY");
  try {
    return { mailer: sesMailer({ region, accessKeyId, secretAccessKey, from }) };
  } catch (e) {
    throw new ConfigError((e as Error).message);
  }
}

const RELAY_TOKEN_RE = /^[A-Za-z0-9_-]{16,128}$/;
/** A lent service's name (the computers' library takes these: @yoyocontrol/account validServices). */
const SERVICE_NAME_RE = /^[a-z][a-z0-9-]{0,31}$/;
/** The names the settings above lend under (set or not): ACCOUNT_TOKEN_SERVICES takes none of them. */
const BUILT_IN_SERVICES = ["relay", "push", "speech", "signal", "web"];

/** `relayTokenFile` / `signalKeyFile`: read ACCOUNT_RELAY_TOKEN_FILE / ACCOUNT_SIGNAL_KEY_FILE as they are now (main.ts:
 *  again when the file changed). */
/** `appleKeyFromFile`: ACCOUNT_APPLE_KEY_FILE's content (main.ts reads it). */
export function configFromEnv(env: Record<string, string | undefined>, secretFromFile?: string, relayTokenFile?: () => string | null, signalKeyFile?: () => string | null, appleKeyFromFile?: string): AccountConfig {
  const need = (k: string) => {
    const v = env[k]?.trim();
    if (!v) throw new ConfigError(`${k} is needed`);
    return v;
  };
  const list = (k: string) => (env[k] ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  const apple = appleFromEnv(env, list, appleKeyFromFile);
  const oidc = !!env.ACCOUNT_OIDC_ISSUER?.trim() || !apple;
  const issuer = oidc ? normalizeIssuer(httpsUrl("ACCOUNT_OIDC_ISSUER", need("ACCOUNT_OIDC_ISSUER"), { path: true })) : APPLE_ISSUER;
  const clientId = oidc ? need("ACCOUNT_OIDC_CLIENT_ID") : "";
  const clientSecret = oidc ? ((env.ACCOUNT_OIDC_CLIENT_SECRET?.trim() || secretFromFile?.trim()) ?? "") : "";
  // Apple as the OpenID provider (a web page's Sign in with Apple): its client secret is a short JWT signed with the
  // Sign in with Apple key, made for each request — none to give
  const appleSecret = oidc && issuer === APPLE_ISSUER && !clientSecret && apple?.client ? { ...apple.client, clientId } : null;
  if (oidc && !clientSecret && !appleSecret) {
    throw new ConfigError(issuer === APPLE_ISSUER
      ? "Sign in with Apple on the web signs its client secret with the Sign in with Apple key: give ACCOUNT_APPLE_TEAM_ID, ACCOUNT_APPLE_KEY_ID and ACCOUNT_APPLE_KEY (with ACCOUNT_APPLE_AUDIENCES), or ACCOUNT_OIDC_CLIENT_SECRET"
      : "ACCOUNT_OIDC_CLIENT_SECRET (or ACCOUNT_OIDC_CLIENT_SECRET_FILE) is needed: the account server is a confidential client");
  }
  const publicUrl = httpsUrl("ACCOUNT_PUBLIC_URL", need("ACCOUNT_PUBLIC_URL"));
  const appRedirects = list("ACCOUNT_APP_REDIRECTS");
  for (const r of appRedirects) {
    let u: URL;
    try {
      u = new URL(r);
    } catch {
      throw new ConfigError(`ACCOUNT_APP_REDIRECTS: ${r} is not a URL`);
    }
    if (u.hash) throw new ConfigError(`ACCOUNT_APP_REDIRECTS: ${r} has a fragment`);
    if (u.protocol === "http:" && !isLocalHost(u.hostname)) throw new ConfigError(`ACCOUNT_APP_REDIRECTS: ${r} is plain http`);
    if (["javascript:", "data:", "file:", "blob:"].includes(u.protocol)) throw new ConfigError(`ACCOUNT_APP_REDIRECTS: ${r}`);
  }
  const webRedirects = list("ACCOUNT_WEB_REDIRECTS").map((r) => httpsUrl("ACCOUNT_WEB_REDIRECTS", r, { path: true }));
  // (a code that goes back to one of these makes a web page's key-bound session: no app's address may be one too)
  for (const r of webRedirects) {
    if (appRedirects.includes(r) || r === `${publicUrl}/v1/app-return`) throw new ConfigError(`ACCOUNT_WEB_REDIRECTS: ${r} is an app's redirect too`);
  }
  const appleAppIds = list("ACCOUNT_APPLE_APP_IDS");
  for (const a of appleAppIds) if (!/^[A-Z0-9]{10}\.[A-Za-z0-9.-]+$/.test(a)) throw new ConfigError(`ACCOUNT_APPLE_APP_IDS: ${a} is not TEAMID.bundle.id`);
  const flag = (k: string) => {
    const v = (env[k] ?? "").trim();
    if (v === "" || v === "0") return false;
    if (v === "1") return true;
    throw new ConfigError(`${k} is 1 or 0, not ${v}`);
  };
  const port = Number(env.ACCOUNT_PORT ?? 4490);
  if (!Number.isInteger(port) || port <= 0 || port > 65535) throw new ConfigError("ACCOUNT_PORT");
  const relayUrl = env.ACCOUNT_RELAY_URL?.trim();
  const fixedToken = env.ACCOUNT_RELAY_TOKEN?.trim() || "";
  const relayTokenNow = (): string | null => {
    const t = fixedToken || relayTokenFile?.()?.trim() || "";
    return RELAY_TOKEN_RE.test(t) ? t : null;
  };
  if (relayUrl && relayTokenNow() === null) throw new ConfigError("ACCOUNT_RELAY_URL needs ACCOUNT_RELAY_TOKEN (or ACCOUNT_RELAY_TOKEN_FILE): the relay's token for this server's accounts, 16-128 of [A-Za-z0-9_-]");
  if (!relayUrl && (fixedToken || relayTokenFile)) throw new ConfigError("ACCOUNT_RELAY_TOKEN without ACCOUNT_RELAY_URL");
  const signalUrl = env.ACCOUNT_SIGNAL_URL?.trim();
  const fixedKey = env.ACCOUNT_SIGNAL_KEY?.trim() || "";
  const signalKeyNow = (): string | null => {
    const k = fixedKey || signalKeyFile?.()?.trim() || "";
    // (never the relay token: that one rides in every relay URL a computer hands its devices)
    return RELAY_TOKEN_RE.test(k) && k !== relayTokenNow() ? k : null;
  };
  if (signalUrl && !relayUrl) throw new ConfigError("ACCOUNT_SIGNAL_URL needs ACCOUNT_RELAY_URL: browsers post their offers there with the relay's token");
  if (signalUrl && signalKeyNow() === null) throw new ConfigError("ACCOUNT_SIGNAL_URL needs ACCOUNT_SIGNAL_KEY (or ACCOUNT_SIGNAL_KEY_FILE): the signaling service's computer key for this server's accounts, 16-128 of [A-Za-z0-9_-], not the relay token");
  if (!signalUrl && (fixedKey || signalKeyFile)) throw new ConfigError("ACCOUNT_SIGNAL_KEY without ACCOUNT_SIGNAL_URL");
  const pushUrl = env.ACCOUNT_PUSH_URL?.trim();
  const speechUrl = env.ACCOUNT_SPEECH_URL?.trim();
  let wire: Wire;
  try {
    wire = new Wire(env.ACCOUNT_NAMESPACE?.trim() || undefined);
  } catch (e) {
    throw new ConfigError(`ACCOUNT_NAMESPACE: ${(e as Error).message}`);
  }
  const services: ServiceSpec[] = [];
  if (relayUrl) {
    const url = originOf("ACCOUNT_RELAY_URL", relayUrl);
    services.push({ name: "relay", kind: "fixed", value: () => {
      const token = relayTokenNow();
      return token ? { url, token } : null;
    } });
  }
  if (pushUrl) services.push({ name: "push", kind: "token", url: originOf("ACCOUNT_PUSH_URL", pushUrl), service: "push" });
  if (speechUrl) services.push({ name: "speech", kind: "token", url: originOf("ACCOUNT_SPEECH_URL", speechUrl), service: "speech" });
  if (signalUrl) {
    const url = originOf("ACCOUNT_SIGNAL_URL", signalUrl);
    services.push({ name: "signal", kind: "fixed", value: () => {
      // (lent with the relay only: browsers post their offers there with the relay's token)
      const key = relayTokenNow() ? signalKeyNow() : null;
      return key ? { url, key } : null;
    } });
  }
  if (webRedirects[0]) {
    const url = new URL(webRedirects[0]).origin;
    services.push({ name: "web", kind: "fixed", value: () => ({ url }) });
  }
  // any other service that takes this server's tokens (`name=https://origin`, each its own audience <ns>-<name>)
  for (const entry of list("ACCOUNT_TOKEN_SERVICES")) {
    const eq = entry.indexOf("=");
    const name = eq > 0 ? entry.slice(0, eq).trim() : "";
    if (!SERVICE_NAME_RE.test(name)) throw new ConfigError(`ACCOUNT_TOKEN_SERVICES: ${JSON.stringify(entry)} is not name=https://origin (a name is a lower-case letter, then up to 31 of a-z 0-9 -)`);
    if (services.some((s) => s.name === name) || BUILT_IN_SERVICES.includes(name)) throw new ConfigError(`ACCOUNT_TOKEN_SERVICES: ${name} is lent already`);
    services.push({ name, kind: "token", url: originOf(`ACCOUNT_TOKEN_SERVICES (${name})`, entry.slice(eq + 1).trim()), service: name });
  }
  const appstoreBundle = env.ACCOUNT_APPSTORE_BUNDLE_ID?.trim();
  const appstoreProducts = list("ACCOUNT_APPSTORE_PRODUCTS");
  if (!!appstoreBundle !== appstoreProducts.length > 0) throw new ConfigError("ACCOUNT_APPSTORE_BUNDLE_ID and ACCOUNT_APPSTORE_PRODUCTS go together");
  if (appstoreBundle && !BUNDLE_RE.test(appstoreBundle)) throw new ConfigError(`ACCOUNT_APPSTORE_BUNDLE_ID: ${appstoreBundle} is not a bundle id`);
  const cfg: AccountConfig = {
    issuer,
    oidc,
    clientId,
    clientSecret,
    appleSecret,
    publicUrl,
    allow: parseAllow(env.ACCOUNT_ALLOW),
    open: flag("ACCOUNT_OPEN"),
    recheck: flag("ACCOUNT_IDP_RECHECK"),
    appRedirects,
    webRedirects,
    appleAppIds,
    idpName: env.ACCOUNT_IDP_NAME?.trim() || (oidc && issuer !== APPLE_ISSUER ? new URL(issuer).host : "Apple"),
    serverName: env.ACCOUNT_SERVER_NAME?.trim() || new URL(publicUrl).host,
    dataDir: env.ACCOUNT_DATA_DIR?.trim() || "/data",
    host: env.ACCOUNT_HOST?.trim() || "127.0.0.1",
    port,
    trustProxy: flag("ACCOUNT_TRUST_PROXY"),
    wire,
    services,
    apple,
    appstore: appstoreBundle ? { bundleId: appstoreBundle, products: appstoreProducts } : null,
    password: passwordFromEnv(env, flag),
  };
  const open = opennessProblem(cfg);
  if (open) throw new ConfigError(open);
  // (anyone with an email address may sign up: on purpose, or for the allow-list's domains only)
  if (cfg.password && !cfg.open && !cfg.allow?.domains.length) throw new ConfigError("email and password let anyone with an email sign up: set ACCOUNT_ALLOW (@domains) or, on purpose, ACCOUNT_OPEN=1");
  return cfg;
}
