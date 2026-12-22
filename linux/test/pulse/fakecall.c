// A stand-in for a call app (voiceline.e2e.mjs): plays a tone and records a microphone, each in its own stream.
//
//   fakecall --tone <hz> [--class <WM_CLASS>]    then a line on stdin each:
//     rec <file> [<source>]   record (s16le mono 16 kHz) into the file, from the default source or the one named;
//                             a recording that runs is closed first, as an app does that opens its microphone again
//     stop                    the recording is closed
//   Its stdin's end ends it. --class: an X window (never mapped) with that class and _NET_WM_PID.
//   fakecall --decode         stdin: Opus packets, each after its u16 LE length; stdout: s16le mono 48 kHz
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <opus/opus.h>
#include <pulse/simple.h>

static double tone;
static volatile int recording;
static char file[512], source[256];
static pthread_t recorder;

static void *play(void *arg) {
  (void)arg;
  pa_sample_spec ss = {PA_SAMPLE_S16LE, 48000, 1};
  pa_buffer_attr attr = {-1, 48000 * 2 / 20, -1, -1, -1};
  pa_simple *s = pa_simple_new(NULL, "call", PA_STREAM_PLAYBACK, NULL, "the other side", &ss, NULL, &attr, NULL);
  int16_t b[480];
  for (long n = 0; s; ) {
    for (int i = 0; i < 480; i++, n++) b[i] = (int16_t)(8000 * sin(2 * M_PI * tone * (double)n / 48000));
    if (pa_simple_write(s, b, sizeof b, NULL) < 0) break;
  }
  return NULL;
}

static void *record(void *arg) {
  (void)arg;
  pa_sample_spec ss = {PA_SAMPLE_S16LE, 16000, 1};
  pa_buffer_attr attr = {-1, -1, -1, -1, 640};
  pa_simple *s = pa_simple_new(NULL, "call", PA_STREAM_RECORD, *source ? source : NULL, "microphone", &ss, NULL, &attr, NULL);
  FILE *f = fopen(file, "wb");
  int16_t b[320];
  while (s && f && recording && pa_simple_read(s, b, sizeof b, NULL) >= 0) fwrite(b, 1, sizeof b, f), fflush(f);
  if (f) fclose(f);
  if (s) pa_simple_free(s);
  return NULL;
}

static void stop(void) {
  if (recording) recording = 0, pthread_join(recorder, NULL);
}

static int decode(void) {
  int err;
  OpusDecoder *d = opus_decoder_create(48000, 1, &err);
  uint8_t head[2], packet[1500];
  int16_t pcm[5760];
  while (fread(head, 1, 2, stdin) == 2) {
    size_t n = head[0] | head[1] << 8;
    if (n > sizeof packet || fread(packet, 1, n, stdin) != n) return 1;
    int got = opus_decode(d, packet, (opus_int32)n, pcm, 5760, 0);
    if (got > 0) fwrite(pcm, 2, (size_t)got, stdout);
  }
  return 0;
}

int main(int argc, char **argv) {
  const char *class = NULL;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--decode")) return decode();
    if (!strcmp(argv[i], "--tone") && i + 1 < argc) tone = atof(argv[++i]);
    else if (!strcmp(argv[i], "--class") && i + 1 < argc) class = argv[++i];
  }
  Display *d = class ? XOpenDisplay(NULL) : NULL;
  if (d) {
    Window w = XCreateSimpleWindow(d, DefaultRootWindow(d), 0, 0, 10, 10, 0, 0, 0);
    XClassHint h = {"call-window", (char *)class};
    XSetClassHint(d, w, &h);
    unsigned long pid = (unsigned long)getpid();
    XChangeProperty(d, w, XInternAtom(d, "_NET_WM_PID", False), XA_CARDINAL, 32, PropModeReplace, (unsigned char *)&pid, 1);
    XSync(d, False);
  }
  pthread_t t;
  if (tone > 0) pthread_create(&t, NULL, play, NULL);
  char l[1024];
  while (fgets(l, sizeof l, stdin)) {
    stop();
    *source = 0;
    if (sscanf(l, "rec %511s %255s", file, source) >= 1) recording = 1, pthread_create(&recorder, NULL, record, NULL);
  }
  stop();
  return 0;
}
