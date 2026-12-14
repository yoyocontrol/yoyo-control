#!/usr/bin/env bash
# uu Link for Android (docs/LINK.md「Kotlin / Android」): builds the Rust core (link/ffi) as shared libraries (.so) for
# the Android ABIs and generates the Kotlin bindings; android/ is the library (AAR) that packs both.
#
#   scripts/link-android.sh build               # → link/target/android/jniLibs/<abi>/libuu_link_ffi.so (gitignored)
#                                               #   and android/link/src/main/kotlin/…/uu_link_ffi.kt (committed)
#   scripts/link-android.sh check               # rebuilds the bindings into a temp dir; fails when the committed file
#                                               #   differs (the binary and the Kotlin must come from the same code)
#
# ABIs: arm64-v8a (aarch64-linux-android), x86_64 (x86_64-linux-android), armeabi-v7a (armv7-linux-androideabi);
# API level 26 (the library's minSdk). Release profile of link/Cargo.toml (fat LTO, panic = abort, stripped), linked
# for 16 KB pages. The NDK: $ANDROID_NDK_HOME / $ANDROID_NDK_ROOT, else the newest under $ANDROID_HOME/ndk.
# cargo needs the network the first time (crates, the Rust targets): run outside a sandbox.
#
# Then the AAR: cd android && ./gradlew :link:assembleRelease   (→ android/link/build/outputs/aar/link-release.aar)
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
link="$root/link"
out="$link/target/android"
generated="$root/android/link/src/main/kotlin/com/yoyocontrol/link"
api=26
# rust target · Android ABI · the NDK's clang prefix
targets=(
  "aarch64-linux-android arm64-v8a aarch64-linux-android"
  "x86_64-linux-android x86_64 x86_64-linux-android"
  "armv7-linux-androideabi armeabi-v7a armv7a-linux-androideabi"
)
lib=libuu_link_ffi.so
export PATH="$HOME/.cargo/bin:$PATH"
# its own target dir: the NDK's compilers and linker flags must not churn the artifacts of plain cargo runs
export CARGO_TARGET_DIR="$link/target/android-cargo"
built="$CARGO_TARGET_DIR"
# the release profile, but with its symbol table: UniFFI reads the bindings' metadata from it (the exported symbols
# alone are not enough); llvm-strip takes it out of the copies in jniLibs
export CARGO_PROFILE_RELEASE_STRIP=false

usage() { sed -n '2,16p' "$0" >&2; exit 2; }

ndk() {
  local dir=${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}
  if [ -z "$dir" ] && [ -n "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}" ]; then
    local sdk=${ANDROID_HOME:-$ANDROID_SDK_ROOT}
    dir=$(ls -d "$sdk"/ndk/*/ 2>/dev/null | sort -V | tail -1 || true)
    dir=${dir%/}
  fi
  if [ -z "$dir" ] || [ ! -d "$dir/toolchains/llvm/prebuilt" ]; then
    echo "link-android: no Android NDK: set ANDROID_NDK_HOME (or ANDROID_HOME with an ndk/<version> in it;" \
      "sdkmanager 'ndk;27.2.12479018')" >&2
    exit 1
  fi
  echo "$dir"
}

# The C compilers, archiver and linker of the NDK for each target (ring, aws-lc and blake3 have C parts).
setup() {
  local ndk_dir host bin
  ndk_dir=$(ndk)
  host=$(ls "$ndk_dir/toolchains/llvm/prebuilt" | head -1)
  bin="$ndk_dir/toolchains/llvm/prebuilt/$host/bin"
  export ANDROID_NDK_ROOT="$ndk_dir" ANDROID_NDK_HOME="$ndk_dir"
  local t triple abi clang env
  for t in "${targets[@]}"; do
    read -r triple abi clang <<<"$t"
    env=$(echo "$triple" | tr 'a-z-' 'A-Z_')
    export "CC_${triple//-/_}=$bin/$clang$api-clang" "CXX_${triple//-/_}=$bin/$clang$api-clang++" \
      "AR_${triple//-/_}=$bin/llvm-ar" "CARGO_TARGET_${env}_LINKER=$bin/$clang$api-clang" \
      "CARGO_TARGET_${env}_RUSTFLAGS=-C link-arg=-Wl,-z,max-page-size=16384"
  done
  STRIP="$bin/llvm-strip"
}

compile() {
  local triple=$1
  (cd "$link" && { rustup target list --installed | grep -qx "$triple" || rustup target add "$triple"; })
  (cd "$link" && cargo rustc --locked --release -p uu-link-ffi --lib --target "$triple" --crate-type cdylib)
}

bindings() {
  local library=$1 dir=$2
  rm -rf "$dir" && mkdir -p "$dir"
  (cd "$link" && cargo run --quiet --locked -p uu-link-ffi --features bindgen --bin uniffi-bindgen -- \
    generate --library "$library" --language kotlin --no-format --out-dir "$dir")
}

build() {
  setup
  local t triple abi clang
  for t in "${targets[@]}"; do
    read -r triple abi clang <<<"$t"
    echo "link-android: building $triple ($abi)"
    compile "$triple"
  done
  local gen="$out/bindings"
  bindings "$built/aarch64-linux-android/release/$lib" "$gen"

  rm -rf "$out/jniLibs"
  for t in "${targets[@]}"; do
    read -r triple abi clang <<<"$t"
    mkdir -p "$out/jniLibs/$abi"
    "$STRIP" --strip-unneeded -o "$out/jniLibs/$abi/$lib" "$built/$triple/release/$lib"
  done

  mkdir -p "$generated"
  cp "$gen/com/yoyocontrol/link/uu_link_ffi.kt" "$generated/uu_link_ffi.kt"
  for t in "${targets[@]}"; do
    read -r triple abi clang <<<"$t"
    printf 'link-android: %-12s %s\n' "$abi" "$(du -h "$out/jniLibs/$abi/$lib" | cut -f1)"
  done
  echo "link-android: $out/jniLibs, $generated/uu_link_ffi.kt"
}

check() {
  setup
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/link-android.XXXXXX")
  trap 'rm -rf "$tmp"; trap - RETURN' RETURN
  compile aarch64-linux-android
  bindings "$built/aarch64-linux-android/release/$lib" "$tmp/gen"
  if ! cmp -s "$tmp/gen/com/yoyocontrol/link/uu_link_ffi.kt" "$generated/uu_link_ffi.kt"; then
    echo "link-android: $generated/uu_link_ffi.kt is not what the code generates: run scripts/link-android.sh build and commit it" >&2
    diff -u "$generated/uu_link_ffi.kt" "$tmp/gen/com/yoyocontrol/link/uu_link_ffi.kt" | head -40 >&2 || true
    return 1
  fi
  echo "link-android: generated bindings match"
}

case "${1:-}" in
  build) build ;;
  check) check ;;
  *) usage ;;
esac
