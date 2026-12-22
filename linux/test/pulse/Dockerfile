# What voiceline.e2e.mjs runs in (run.sh): PulseAudio, an X server for the window's WM_CLASS, a compiler. No desktop, no
# call app: fakecall.c is the app.
FROM node:24-bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends gcc libc6-dev libpulse-dev libopus-dev libx11-dev pulseaudio pulseaudio-utils xvfb \
 && rm -rf /var/lib/apt/lists/* \
 && useradd -m -u 1001 yoyo
