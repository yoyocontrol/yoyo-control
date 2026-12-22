#!/bin/sh
# The voice line (pa-voice.c, pa-opus.c, voiceline.mjs) against a real PulseAudio in a small container that is gone
# afterwards: test/pulse/run.sh [node --test's options]
set -eu
linux="$(cd "$(dirname "$0")/../.." && pwd)"
docker build -q -t yoyo-voice-test "$linux/test/pulse" >/dev/null
exec docker run --rm --init --cpus 2 -v "$linux:/linux:ro" yoyo-voice-test sh -euc '
  cc="gcc -O2 -Wall -Wextra -Werror"
  mkdir -p /opt/yoyo && cp -r /linux/*.mjs /linux/vendor /opt/yoyo/
  $cc -o /opt/yoyo/yoyo-pa-voice /linux/pa-voice.c -lpulse -lX11 -lm &
  $cc -o /opt/yoyo/yoyo-pa-opus /linux/pa-opus.c -lpulse-simple -lpulse -lopus -lm -lpthread &
  $cc -o /usr/local/bin/fakecall /linux/test/pulse/fakecall.c -lpulse-simple -lpulse -lopus -lX11 -lm -lpthread &
  wait
  exec setpriv --reuid 1001 --regid 1001 --clear-groups env HOME=/home/yoyo YOYO_PULSE_E2E=/opt/yoyo node --test "$@" /linux/test/pulse/voiceline.e2e.mjs
' sh "$@"
