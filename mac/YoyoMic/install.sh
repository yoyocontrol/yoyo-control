#!/bin/sh
# Installs build/YoyoMic.driver (build.sh first) where coreaudiod loads drivers from, and restarts coreaudiod so it
# does. Needs an administrator: run it with sudo. Every sound on the Mac stops for a second or two while Core Audio
# restarts; a running Yoyo Control service exits and is started again by its app (README.md). `install.sh remove`
# takes the driver out again.
set -eu
# (a script run for an administrator by another program may get a PATH without the system's own tools)
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
cd "$(dirname "$0")"
DEST="/Library/Audio/Plug-Ins/HAL/YoyoMic.driver"
if [ "$(id -u)" != "0" ]; then
  echo "run as root: sudo $0 ${1:-}" >&2
  exit 1
fi
if [ "${1:-}" = "remove" ]; then
  rm -rf "$DEST"
  killall coreaudiod
  echo "removed $DEST"
  exit 0
fi
[ -d build/YoyoMic.driver ] || { echo "no build/YoyoMic.driver: run build.sh first" >&2; exit 1; }
rm -rf "$DEST"
cp -R build/YoyoMic.driver "$DEST"
chown -R root:wheel "$DEST"
killall coreaudiod
echo "installed $DEST; Core Audio restarted"
