#!/usr/bin/env bash
# Publish a kit to npm (registry.npmjs.org, public, scope @yoyocontrol) from its git-dist tag:
#
#   scripts/npm-publish.sh <pkg> <version> [--dry-run]
#
# What goes to npm is exactly what `scripts/git-dist.sh <pkg> <version>` committed and tagged <pkg>-v<version> (dist/,
# README.md, LICENSE, package.json): a version is built once, and npm gets those bytes — never a second build. A new
# version is therefore `git-dist.sh` first (it builds, tests and tags), then this. Only package.json and the README
# change on the way:
#
# - the README is the package's current one in this checkout (its words, not its code: the tag's may say how it was
#   installed before npm);
# - a dependency on another kit (`git+https://…#<kit>-v<v>` in the tag) becomes `<v>`, and that version must be on npm
#   already (publish the kits it depends on first);
# - `repository` names the public repository and the package's folder (npm shows it, provenance tools read it);
# - `publishConfig.access` is public (a scoped package is private by default).
#
# A version already on npm is left alone (a published version never changes). Run it in a clone of the public
# repository (scripts/public/export.sh): the tags are there. Logging in is yours: `npm login` (npm asks for the second
# factor when publishing; its web prompt can skip the next ones for a few minutes).
set -euo pipefail

usage() { echo "usage: $0 <pkg> <version> [--dry-run]" >&2; exit 2; }
[ $# -ge 2 ] || usage
pkg=$1
version=$2
dry=""
[ "${3:-}" = "--dry-run" ] && dry="--dry-run"
name="@yoyocontrol/$pkg"
tag="$pkg-v$version"

root=$(git -C "$(dirname "$0")/.." rev-parse --show-toplevel)
git -C "$root" rev-parse -q --verify "refs/tags/$tag" >/dev/null || git -C "$root" fetch -q origin "refs/tags/$tag:refs/tags/$tag" 2>/dev/null || {
  echo "no tag $tag: make it with scripts/git-dist.sh $pkg $version first" >&2
  exit 1
}
on_npm() { npm view "$1@$2" version 2>/dev/null | grep -qx "$2"; }
if on_npm "$name" "$version"; then
  echo "$name@$version is on npm already: nothing to do"
  exit 0
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/npm-publish.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
stage="$tmp/package"
mkdir "$stage"
git -C "$root" archive "$tag" | tar -x -C "$stage"
[ -f "$root/packages/$pkg/README.md" ] && cp "$root/packages/$pkg/README.md" "$stage/README.md"
[ "$(node -p "require(process.argv[1]).name + '@' + require(process.argv[1]).version" "$stage/package.json")" = "$name@$version" ] || {
  echo "the tag $tag is not $name@$version" >&2
  exit 1
}

repo=$(git -C "$root" remote get-url origin | sed -E 's#^git@([^:]+):#https://\1/#; s#^ssh://git@#https://#; s#\.git$##')
kits=$(node -e '
  const fs = require("fs");
  const [file, repo, pkg] = process.argv.slice(1);
  const p = JSON.parse(fs.readFileSync(file, "utf8"));
  const out = [];
  for (const [n, spec] of Object.entries(p.dependencies ?? {})) {
    const m = /^git\+https:\/\/.+#([a-z0-9-]+)-v(\d+\.\d+\.\d+)$/.exec(spec);
    if (!n.startsWith("@yoyocontrol/") || !m) continue;
    p.dependencies[n] = m[2];
    out.push(`${n} ${m[2]}`);
  }
  p.repository = { type: "git", url: `git+${repo}.git`, directory: `packages/${pkg}` };
  p.publishConfig = { access: "public" };
  fs.writeFileSync(file, JSON.stringify(p, null, 2) + "\n");
  console.log(out.join("\n"));
' "$stage/package.json" "$repo" "$pkg")
while read -r kit kv; do
  [ -n "$kit" ] || continue
  on_npm "$kit" "$kv" || { echo "$name@$version depends on $kit@$kv, which is not on npm: publish it first" >&2; exit 1; }
done <<< "$kits"

echo "publishing $name@$version from $tag ($(git -C "$root" rev-parse --short "$tag^{commit}"))${dry:+ (dry run)}"
(cd "$stage" && npm publish --access public $dry)
