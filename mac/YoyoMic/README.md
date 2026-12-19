# Yoyo Mic

A virtual microphone for the voice line (`GET /voice-line?mic=1`, ../../docs/LOCAL-API.md「语音线路」): an input-only
Core Audio AudioServerPlugIn (`YoyoMic.c`), one device "Yoyo Mic" (UID `ca.sarria.yoyocontrol.mic.device`), one mono
Float32 stream at 48 kHz. Apps record it like any microphone; what they read is what the service feeds it.

## Why a driver

A loopback device (BlackHole) is the obvious way to put a voice into an app's microphone, and it does not work for
calls: an app that uses Apple's voice processing (VoiceProcessingIO: most chat apps' calls, FaceTime) cancels as echo
**everything the Mac is playing, on any device**, so a voice that reaches a microphone by being played never reaches
the other side. Measured 2026-11-12 with a test app holding the microphone permission, the same speech at its peak:
0.6–0.8 read plainly, 0.0001–0.0002 through voice processing; a wrapper aggregate around the loopback (0.011) and an
input-only tap device of the playing process (0.00007) were cancelled too. Yoyo Mic's samples are never played: through
voice processing they read 0.45–0.74, and the other side of a real call heard them at once.

## The feed

The service hands the samples to the driver as custom properties of the device (global scope, main element, all
CFPropertyList). These four-character codes are the contract: the voice line feeds any device that has `'nvpc'`
(`YOYO_VOICE_MIC=<uid>` names another one), so they stay as they are.

| Property | | |
| --- | --- | --- |
| `'nvpc'` | set | CFData of Float32 mono 48 kHz samples (≤ 1 s), appended to the feed |
| `'nvfl'` | get | CFNumber: the frames waiting ahead of the device's clock |
| `'nvcl'` | set (any value) | the feed is emptied (what was placed for the future is not read) |

- The service sends 10 ms at a time, paced by the host clock (`mach_absolute_time`), the clock the device's time stamps
  come from: it neither runs ahead nor falls behind while a line speaks.
- The driver places what arrives 20 ms ahead of its clock (after a pause: again 20 ms ahead), at most 0.3 s ahead (a
  sender that runs ahead loses the excess). A ring indexed by device sample time (1.37 s): every app recording the device
  reads the same samples at the same sample times (each client has its own IO cycle, so reading does not consume). A
  time nothing was fed for reads as silence. Nothing is kept while no app records the device.

## Build, test, install

```sh
mac/YoyoMic/build.sh              # build/YoyoMic.driver (arm64 + x86_64), signed with SIGN_IDENTITY, else the first
                                  # "Apple Development" identity, else ad-hoc
mac/YoyoMic/test.sh               # loads a test build outside coreaudiod and drives its interface (every property's
                                  # size, the feed read back in place by two readers, the cap, a flush); ASan + UBSan
sudo mac/YoyoMic/install.sh       # copies it to /Library/Audio/Plug-Ins/HAL and restarts coreaudiod
sudo mac/YoyoMic/install.sh remove
```

Installing needs an administrator once per Mac. Restarting coreaudiod stops every sound for a second or two; a running
Yoyo Control service exits on the restart (`AudioServiceWatch`) and its app starts a fresh one, open voice lines end and
their clients reopen. Device ids change at every coreaudiod restart: find the device by its UID.

Recording the device needs the recording app's Microphone permission like any microphone (without it Core Audio hands
that app zeros, while the driver's IO runs and the feed is kept).
