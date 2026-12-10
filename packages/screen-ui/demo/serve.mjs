// Serves the demo: the page from here, the packages' dist from their folders (link-web's only for `?link=`).
// `PORT` (default 8790). `?csp=1` on the page: served under a strict page policy, the one a host's hosted page has
// (script from this origin only, WebAssembly allowed, no inline script but the page's import map by its hash, no
// blob: script): what a host's page refuses shows here, not only in that host's build.
import { createHash } from "node:crypto";
import { createServer } from "node:http";
import { readFile } from "node:fs/promises";
import { extname, join, normalize } from "node:path";
import { fileURLToPath } from "node:url";

const here = fileURLToPath(new URL(".", import.meta.url));
const roots = { "/screen-ui/": join(here, "../dist"), "/screen-web/": join(here, "../../screen-web/dist"), "/link-web/": join(here, "../../link-web/dist"), "/": here };
const types = { ".html": "text/html", ".js": "text/javascript", ".mjs": "text/javascript", ".css": "text/css", ".map": "application/json", ".wasm": "application/wasm" };

/** The strict policy for `body` (the page's HTML): its inline import map allowed by hash, nothing else inline. */
function strictPolicy(body) {
  const map = /<script type="importmap">([\s\S]*?)<\/script>/.exec(body.toString())?.[1] ?? "";
  const hash = createHash("sha256").update(map).digest("base64");
  return [
    "default-src 'self'",
    `script-src 'self' 'wasm-unsafe-eval' 'sha256-${hash}'`,
    "style-src 'self' 'unsafe-inline'",
    "img-src * data: blob:",
    "media-src 'self' data: blob:",
    "connect-src 'self' https: http: wss: ws:",
    "worker-src 'self' blob:",
    "object-src 'none'",
    "base-uri 'none'",
  ].join("; ");
}

createServer(async (req, res) => {
  const url = new URL(req.url, "http://x");
  const path = decodeURIComponent(url.pathname);
  const [prefix, root] = Object.entries(roots).find(([p]) => path.startsWith(p));
  const rel = normalize(path.slice(prefix.length) || "index.html");
  if (rel.startsWith("..")) return res.writeHead(400).end();
  try {
    const body = await readFile(join(root, rel === "." ? "index.html" : rel));
    const type = types[extname(rel)] ?? "application/octet-stream";
    const policy = type === "text/html" && url.searchParams.get("csp") === "1" ? { "content-security-policy": strictPolicy(body) } : {};
    res.writeHead(200, { "content-type": type, "cache-control": "no-store", ...policy }).end(body);
  } catch {
    res.writeHead(404).end("not found");
  }
}).listen(Number(process.env.PORT ?? 8790), () => console.log(`demo on http://localhost:${process.env.PORT ?? 8790}/`));
