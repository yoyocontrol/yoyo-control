#!/bin/sh
# Builds build/YoyoMic.driver: the virtual microphone the voice line feeds (YoyoMic.c, README.md). One C file, system
# frameworks only; signed with SIGN_IDENTITY, else the keychain's first "Apple Development: …" identity, else ad-hoc.
#
# It is not installed from here: coreaudiod loads drivers from /Library/Audio/Plug-Ins/HAL, which is root's
# (install.sh, once, with an administrator's password).
set -eu
cd "$(dirname "$0")"
OUT="build/YoyoMic.driver"
STAGE="build/.YoyoMic.driver.staging"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS"
clang -bundle -O2 -Wall -Wextra -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 YoyoMic.c \
  -o "$STAGE/Contents/MacOS/YoyoMic" -framework CoreAudio -framework CoreFoundation
cp Info.plist "$STAGE/Contents/Info.plist"
if [ -z "${SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)
fi
codesign --force --sign "${SIGN_IDENTITY:--}" --identifier ca.sarria.yoyocontrol.mic "$STAGE"
codesign --verify --strict "$STAGE"
rm -rf "$OUT"
mv "$STAGE" "$OUT"
echo "built $(pwd)/$OUT (signed with ${SIGN_IDENTITY:--})"
