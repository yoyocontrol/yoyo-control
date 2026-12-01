import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const pkg = JSON.parse(readFileSync(join(root, "package.json"), "utf8")) as { exports: Record<string, { types: string; default: string }> };

/** The source file an entry is built from (`./dist/x.js` ← `src/x.ts`). */
const sourceOf = (entry: { default: string }) => join(root, entry.default.replace(/^\.\/dist\//, "src/").replace(/\.js$/, ".ts"));

test("every entry is built from a source file, and says where its types are", () => {
  for (const [name, entry] of Object.entries(pkg.exports)) {
    assert.ok(existsSync(sourceOf(entry)), `${name}: ${sourceOf(entry)}`);
    assert.equal(entry.types, entry.default.replace(/\.js$/, ".d.ts"), name);
  }
  assert.deepEqual(Object.keys(pkg.exports), [".", "./identity", "./addresses", "./portmap", "./signal", "./devices"]);
});

test("each piece's entry has what it is for; the root has the three pieces as before", async () => {
  const identity = await import("../src/identity.js");
  const addresses = await import("../src/addresses.js");
  const portmap = await import("../src/portmap.js");
  const all = await import("../src/index.js");
  assert.equal(typeof identity.loadOrCreateIdentity, "function");
  assert.equal(typeof addresses.interfaceAddresses, "function");
  assert.equal(typeof portmap.PortMapping, "function");
  assert.equal(typeof portmap.nodeNetwork, "function");
  assert.equal(typeof portmap.overrideNetwork, "function");
  for (const name of ["loadOrCreateIdentity", "interfaceAddresses", "parseEndpoint", "PortMapping", "nodeNetwork", "overrideNetwork", "accountStatement", "writePrivate"]) {
    assert.equal(typeof (all as Record<string, unknown>)[name], "function", name);
  }
});
