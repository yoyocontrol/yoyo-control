// yoyo-pa-voice: a voice line on Linux (docs/LOCAL-API.md「语音线路」, voiceline.mjs) — one app's sound heard, a
// synthetic voice spoken into a microphone that app records, and whether the app records a microphone now. The server
// starts one per line (`GET /voice-line` with `app=` / `pid=` or `mic=1`); its stdin / stdout carry the line's own frames,
// `[u8 type][u32 BE length][payload]`, type 1 = JSON, type 2 = PCM s16le mono: the same as windows/winvoice.c's. The end
// of stdin (or SIGTERM) ends it. PulseAudio, or PipeWire's PulseAudio server, over libpulse; one thread, one main loop.
//
// - **The app** (`--app`, or `--pid <n>`): the processes whose program (comm, the executable's or argv[0]'s file name) or
//   whose window's WM_CLASS (class or instance, `_NET_WM_PID`) is the name given, case ignored, with their descendants;
//   looked for again every 0.5 s (the windows every 2 s, in a child process: a dead X server ends only that). Its streams
//   are those PulseAudio says came from one of them (`application.process.id`), or from a program of that name (a sandbox
//   with process ids of its own).
// - **Hearing**: every playing stream of the app is recorded by itself (pa_stream_set_monitor_stream: what that one
//   stream gives its sink), mixed, at `--hear` Hz mono, 20 ms frames in real time (silence filled in). The stream stays
//   where it is: whoever heard it still does.
// - **Speaking** (`--mic`): a null sink (`yoyo_voice_out`) the voice is played into and a remap source (`yoyo_voice_mic`) on
//   its monitor, which apps show as a microphone (many leave monitors out). While the line is open it is the default
//   source; the app's recordings on another device are moved to it, at once (PulseAudio says when one opens). Making it the
//   default takes along whatever recorded the old one — the desktop's monitor often, `/audio`'s capture on it —: those of
//   others go back at once.
//   Not when the only output is PulseAudio's stand-in `auto_null`: it goes away when another sink comes, the app would
//   play into ours, and the call would hear itself.
// - **Leaving nothing behind**: both modules carry `yoyo.voice.line=<tag>`, and so does the PulseAudio client of the helper
//   that made them: modules whose client is gone are a dead line's, and only those are unloaded (never another's). The
//   default source from before is in `--state <file>` ("<tag>\n<name>\n"). Done at the end, before a `--mic` line opens,
//   and by `--restore` (the server's start, and after a helper that died).
//
// stdin (from the server):  {"t":"rate","hz":N}  the rate of the voice that follows (8000…48000; 16000 until one comes)
//                           {"t":"mark","id":N}  answered with {"t":"marked","id":N} once everything before it played
//                           {"t":"clear"}        what is queued is dropped; the marks waiting are answered at once
//                           PCM                  the voice, as fast as it comes (queued, played in real time)
// stdout (to the server):   {"t":"ready","app":{"id":"zoom","pids":[…]}|null,"mic":{"device":…,"uid":…,"fed":true}|null}
//                           | {"t":"error","error":"…","status":404|409|503}   first, exactly one of them (exit after an error)
//                           {"t":"recording","on":bool,"device":"…"|null,"ours":bool}   at open and on every change
//                           {"t":"gone"}         the app has no process any more (once; again after it came back)
//                           {"t":"marked","id":N}
//                           {"t":"error","error":"…"}   PulseAudio went away: the line ends
//                           PCM                  the app's sound at --hear Hz, 20 ms a frame (with --app / --pid)
//
// --probe [--server <cookie>]: {"loopback":bool,"cable":bool,"server":"<cookie>"} on stdout (the server's /status.features):
// an app can be heard; a microphone can be made. The latter is tried (a module load that must fail) unless the server is
// the one named, which allowed it before. stderr: log lines.
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <pulse/pulseaudio.h>

#define SINK_NAME "yoyo_voice_out"
#define SOURCE_NAME "yoyo_voice_mic"
#define MIC_LABEL "Yoyo Voice Microphone"
#define TAG_KEY "yoyo.voice.line"
#define NAME_MAX_ 256
/** The voice's rate in the null sink. */
#define RATE 48000
#define TICK_US 20000
#define SCAN_US 500000
/** Scans PulseAudio's events ask for: this long after the first of them. */
#define SOON_US 10000
/** The app's windows are looked at this often. */
#define WINDOWS_US 2000000
/** A move has this long to show (PipeWire's comes later than its answer); after MOVE_TRIES the recording stays. */
#define MOVE_US 300000
#define MOVE_TRIES 3
/** stdout holds this much for a server that reads slowly; the app's sound beyond it is dropped (never a JSON line). */
#define OUT_MAX (256 << 10)

static volatile sig_atomic_t quit;
static pa_mainloop *loop;
static pa_mainloop_api *api;
static pa_context *ctx;
static char tag[64];
static const char *state_file;
/** Why the line ends, when it isn't the server's doing. */
static char broken[300];

static void logf_(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void logf_(const char *fmt, ...) {
  char buf[1024];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, sizeof buf, fmt, ap);
  va_end(ap);
  fprintf(stderr, "yoyo-pa-voice: %s\n", buf);
}

static void break_line(const char *why) {
  if (!*broken) snprintf(broken, sizeof broken, "%s", why);
  quit = 1;
}

static void *need(void *p) {
  if (!p) abort();
  return p;
}

static void copy_name(char *to, const char *from) { snprintf(to, NAME_MAX_, "%s", from ? from : ""); }

// ---- frames out (never blocking: a slow reader must not stop the voice)

typedef struct {
  char *p;
  size_t n, cap;
} buf_t;

static void buf_add(buf_t *b, const void *p, size_t n) {
  if (b->n + n > b->cap) b->p = need(realloc(b->p, b->cap = (b->n + n) * 2));
  if (n) memcpy(b->p + b->n, p, n);
  b->n += n;
}
static void buf_str(buf_t *b, const char *s) { buf_add(b, s, strlen(s)); }
static void buf_num(buf_t *b, double v) {
  char s[40];
  snprintf(s, sizeof s, "%.17g", v);
  buf_str(b, s);
}
static void buf_json(buf_t *b, const char *s) {
  buf_str(b, "\"");
  for (; *s; s++) {
    unsigned char c = (unsigned char)*s;
    char e[8];
    if (c == '"' || c == '\\') snprintf(e, sizeof e, "\\%c", c), buf_str(b, e);
    else if (c < 0x20) snprintf(e, sizeof e, "\\u%04x", c), buf_str(b, e);
    else buf_add(b, s, 1);
  }
  buf_str(b, "\"");
}

static buf_t out;
static size_t out_sent;
static int out_gone;
static pa_io_event *out_event;

static void flush_out(void) {
  while (!out_gone && out_sent < out.n) {
    ssize_t w = write(1, out.p + out_sent, out.n - out_sent);
    if (w > 0) out_sent += (size_t)w;
    else if (w < 0 && errno == EINTR) continue;
    else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
    else out_gone = 1, quit = 1;  // the server went away
  }
  if (out_gone || out_sent == out.n) out.n = out_sent = 0;
  if (out_event) api->io_enable(out_event, out.n ? PA_IO_EVENT_OUTPUT : PA_IO_EVENT_NULL);
}

static void send_frame(uint8_t type, const void *p, size_t n) {
  if (out_gone || (type == 2 && out.n - out_sent > OUT_MAX)) return;
  if (out_sent) {
    memmove(out.p, out.p + out_sent, out.n - out_sent);
    out.n -= out_sent, out_sent = 0;
  }
  uint8_t head[5] = {type, (uint8_t)(n >> 24), (uint8_t)(n >> 16), (uint8_t)(n >> 8), (uint8_t)n};
  buf_add(&out, head, 5);
  buf_add(&out, p, n);
  flush_out();
}

static void send_json(buf_t *b) {
  send_frame(1, b->p, b->n);
  free(b->p);
}

/** What is still queued for the server goes out, for at most `ms`. */
static void drain_out(int ms) {
  for (flush_out(); out.n && ms > 0; ms -= 20) {
    struct pollfd fd = {.fd = 1, .events = POLLOUT};
    poll(&fd, 1, 20);
    flush_out();
  }
}

static int send_error(int status, const char *message) {
  buf_t b = {0};
  buf_str(&b, "{\"t\":\"error\",\"error\":");
  buf_json(&b, message);
  if (status) buf_str(&b, ",\"status\":"), buf_num(&b, status);
  buf_str(&b, "}");
  send_json(&b);
  if (status) logf_("refused (%d): %s", status, message);
  return 0;
}

// A tiny reader for the JSON the server sends (flat objects, known keys): where the value of `key` starts.
static const char *json_key(const char *j, const char *key) {
  char pat[64];
  snprintf(pat, sizeof pat, "\"%s\"", key);
  for (const char *p = strstr(j, pat); p; p = strstr(p + 1, pat)) {
    const char *q = p + strlen(pat);
    while (*q == ' ') q++;
    if (*q++ != ':') continue;
    while (*q == ' ') q++;
    return q;
  }
  return NULL;
}

static int json_is(const char *j, const char *key, const char *value) {
  const char *p = json_key(j, key);
  size_t n = strlen(value);
  return p && *p == '"' && !strncmp(p + 1, value, n) && p[1 + n] == '"';
}

static double json_number(const char *j, const char *key) {
  const char *p = json_key(j, key);
  return p && (*p == '-' || isdigit((unsigned char)*p)) ? strtod(p, NULL) : 0;
}

// ---- the app's processes

static const char *line_app;
static int line_pid, hearing; /* hearing: one of the two */

typedef struct {
  int pid, ppid, in;
} Proc;
static Proc *procs;
static int nprocs, procs_cap;
/** The processes of the windows whose WM_CLASS is the app's, and that class as it is spelled. */
static int window_pids[256], nwindow_pids;
static char window_class[NAME_MAX_];

/** `s`'s file name (a Windows program's too: Wine), without ".exe", is the app's name. */
static int is_app_name(const char *s) {
  for (const char *p = s; *p; p++)
    if (*p == '/' || *p == '\\') s = p + 1;
  size_t n = strlen(s), want = strlen(line_app);
  if (!n) return 0;
  if (!strcasecmp(s, line_app)) return 1;
  if (n > 4 && !strcasecmp(s + n - 4, ".exe")) n -= 4;
  if (want > 4 && !strcasecmp(line_app + want - 4, ".exe")) want -= 4;
  return n == want && !strncasecmp(s, line_app, n);
}

/** /proc/<pid>/<file>'s first bytes ("" when it can't be read). */
static void proc_text(int pid, const char *file, char *to, size_t cap) {
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/%s", pid, file);
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  ssize_t n = fd < 0 ? -1 : read(fd, to, cap - 1);
  to[n > 0 ? n : 0] = 0;
  if (fd >= 0) close(fd);
}

static void proc_exe(int pid, char *to, size_t cap) {
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/exe", pid);
  ssize_t n = readlink(path, to, cap - 1);
  to[n > 0 ? n : 0] = 0;
  char *gone = strstr(to, " (deleted)");  // updated while it runs
  if (gone) *gone = 0;
}

static int proc_is_app(int pid) {
  if (line_pid) return pid == line_pid;
  for (int i = 0; i < nwindow_pids; i++)
    if (window_pids[i] == pid) return 1;
  char s[4096];
  proc_text(pid, "comm", s, sizeof s);
  s[strcspn(s, "\n")] = 0;
  if (is_app_name(s)) return 1;
  proc_exe(pid, s, sizeof s);
  if (is_app_name(s)) return 1;
  proc_text(pid, "cmdline", s, sizeof s);  // argv[0]: up to the first NUL
  return is_app_name(s);
}

static int by_pid(const void *a, const void *b) { return ((const Proc *)a)->pid - ((const Proc *)b)->pid; }
static Proc *proc_of(int pid) {
  Proc key = {.pid = pid};
  return nprocs ? bsearch(&key, procs, (size_t)nprocs, sizeof *procs, by_pid) : NULL;
}

/** /proc read again: `in` = 1 the app's own processes, 2 their descendants. How many there are. */
static int read_procs(void) {
  nprocs = 0;
  DIR *d = opendir("/proc");
  if (!d) return 0;
  int self = (int)getpid(), found = 0;
  for (struct dirent *e; (e = readdir(d));) {
    int pid = atoi(e->d_name);
    if (pid <= 0 || pid == self) continue;
    char stat[512];
    proc_text(pid, "stat", stat, sizeof stat);
    char *after = strrchr(stat, ')'), state = 0;  // the name before it may hold anything
    int ppid = 0;
    if (!after || sscanf(after + 1, " %c %d", &state, &ppid) != 2 || state == 'Z' || state == 'X') continue;
    if (nprocs == procs_cap) procs = need(realloc(procs, sizeof *procs * (size_t)(procs_cap = procs_cap ? procs_cap * 2 : 512)));
    procs[nprocs++] = (Proc){pid, ppid, proc_is_app(pid)};
  }
  closedir(d);
  qsort(procs, (size_t)nprocs, sizeof *procs, by_pid);
  for (int grew = 1; grew;) {
    grew = 0;
    for (int i = 0; i < nprocs; i++) {
      Proc *up = procs[i].in ? NULL : proc_of(procs[i].ppid);
      if (up && up->in) procs[i].in = 2, grew = 1;
    }
  }
  for (int i = 0; i < nprocs; i++) found += procs[i].in != 0;
  return found;
}

static int is_root(const Proc *p) {
  Proc *up = proc_of(p->ppid);
  return p->in == 1 && !(up && up->in);
}

// ---- the app's windows: a child process walks the X tree and writes "<pid> <class>\n" a window

static int ignore_x_error(Display *d, XErrorEvent *e) {
  (void)d, (void)e;  // a window that went away meanwhile
  return 0;
}

static void walk_windows(Display *d, Window w, Atom pid_atom, int depth) {
  XClassHint hint = {NULL, NULL};
  if (XGetClassHint(d, w, &hint)) {
    if ((hint.res_class && !strcasecmp(hint.res_class, line_app)) || (hint.res_name && !strcasecmp(hint.res_name, line_app))) {
      Atom type;
      int fmt;
      unsigned long n = 0, left;
      unsigned char *v = NULL;
      if (XGetWindowProperty(d, w, pid_atom, 0, 1, False, XA_CARDINAL, &type, &fmt, &n, &left, &v) == Success && v && fmt == 32 && n)
        printf("%lu %s\n", *(unsigned long *)v, hint.res_class && *hint.res_class ? hint.res_class : line_app);
      if (v) XFree(v);
    }
    if (hint.res_name) XFree(hint.res_name);
    if (hint.res_class) XFree(hint.res_class);
    return;
  }
  if (depth >= 3) return;
  Window root, parent, *kids = NULL;
  unsigned n = 0;
  if (!XQueryTree(d, w, &root, &parent, &kids, &n)) return;
  for (unsigned i = 0; i < n; i++) walk_windows(d, kids[i], pid_atom, depth + 1);
  if (kids) XFree(kids);
}

static int windows_fd = -1;
static pid_t windows_child;
static buf_t windows_text;

static void windows_start(void) {
  int fds[2];
  if (windows_fd >= 0 || !getenv("DISPLAY") || pipe(fds)) return;
  windows_child = fork();
  if (windows_child == 0) {
    // every window of the root, mapped or not: an app closed to its tray icon keeps its window
    signal(SIGTERM, SIG_DFL), signal(SIGINT, SIG_DFL), signal(SIGHUP, SIG_DFL);
    alarm(5);
    int null = open("/dev/null", O_RDWR);
    if (dup2(fds[1], 1) < 0 || dup2(null, 0) < 0) _exit(1);
    XSetErrorHandler(ignore_x_error);
    Display *d = XOpenDisplay(NULL);
    if (d) walk_windows(d, DefaultRootWindow(d), XInternAtom(d, "_NET_WM_PID", False), 0);
    fflush(stdout);
    _exit(0);
  }
  close(fds[1]);
  if (windows_child < 0) {
    close(fds[0]);
    return;
  }
  windows_fd = fds[0];
  fcntl(windows_fd, F_SETFD, FD_CLOEXEC);
  windows_text.n = 0;
}

/** What the child wrote is read; at its end the windows' processes are the new ones (1). */
static int windows_read(void) {
  char b[1024];
  ssize_t n = read(windows_fd, b, sizeof b);
  if (n < 0 && errno == EINTR) return 0;
  if (n > 0) {
    buf_add(&windows_text, b, (size_t)n);
    return 0;
  }
  close(windows_fd), windows_fd = -1;
  waitpid(windows_child, NULL, 0);
  buf_add(&windows_text, "", 1);
  nwindow_pids = 0;
  char *save = NULL;
  for (char *l = strtok_r(windows_text.p, "\n", &save); l; l = strtok_r(NULL, "\n", &save)) {
    char *sp = strchr(l, ' ');
    if (!sp || nwindow_pids == 256) continue;
    window_pids[nwindow_pids++] = atoi(l);
    copy_name(window_class, sp + 1);
  }
  return 1;
}

// ---- PulseAudio, asked and waited for (opening and closing a line)

/** One turn of the main loop, at most `ms`. */
static void turn(int ms) {
  if (pa_mainloop_prepare(loop, ms * 1000) < 0 || pa_mainloop_poll(loop) < 0 || pa_mainloop_dispatch(loop) < 0) quit = 1;
}

static int deadline_passed(pa_usec_t until) { return pa_rtclock_now() >= until; }

/** `op` done (1), or not in 2 s / the connection gone (0). */
static int wait_op(pa_operation *op) {
  if (!op) return 0;
  pa_usec_t until = pa_rtclock_now() + 2000000;
  while (pa_operation_get_state(op) == PA_OPERATION_RUNNING && !deadline_passed(until)) turn(50);
  int ok = pa_operation_get_state(op) == PA_OPERATION_DONE;
  if (!ok) pa_operation_cancel(op);
  pa_operation_unref(op);
  return ok;
}

static int op_ok;
static void on_success(pa_context *c, int success, void *arg) {
  (void)c, (void)arg;
  op_ok = success;
}
#define DO(call) (op_ok = 0, wait_op(call) && op_ok)

static int pulse_connect(const char *line_tag) {
  loop = need(pa_mainloop_new());
  api = pa_mainloop_get_api(loop);
  pa_proplist *p = pa_proplist_new();
  pa_proplist_sets(p, PA_PROP_APPLICATION_NAME, "Yoyo voice line");
  if (line_tag) pa_proplist_sets(p, TAG_KEY, line_tag);
  ctx = need(pa_context_new_with_proplist(api, NULL, p));
  pa_proplist_free(p);
  if (pa_context_connect(ctx, NULL, PA_CONTEXT_NOAUTOSPAWN, NULL) < 0) return 0;
  pa_usec_t until = pa_rtclock_now() + 3000000;
  while (!quit && !deadline_passed(until)) {
    pa_context_state_t s = pa_context_get_state(ctx);
    if (s == PA_CONTEXT_READY) return 1;
    if (!PA_CONTEXT_IS_GOOD(s)) return 0;
    turn(50);
  }
  return 0;
}

typedef struct {
  char sink[NAME_MAX_], source[NAME_MAX_], name[NAME_MAX_];
  uint32_t cookie;
} Server;
static void on_server(pa_context *c, const pa_server_info *i, void *arg) {
  (void)c;
  Server *s = arg;
  if (!i) return;
  copy_name(s->sink, i->default_sink_name);
  copy_name(s->source, i->default_source_name);
  copy_name(s->name, i->server_name);
  s->cookie = i->cookie;
}
static int get_server(Server *s) {
  memset(s, 0, sizeof *s);
  return wait_op(pa_context_get_server_info(ctx, on_server, s));
}

/** Whether there is a real sink (one that isn't ours, nor `auto_null`, PulseAudio's stand-in for none). */
static void on_real_sink(pa_context *c, const pa_sink_info *i, int eol, void *arg) {
  (void)c;
  if (!eol && strcmp(i->name, "auto_null") && strncmp(i->name, SINK_NAME, strlen(SINK_NAME))) *(int *)arg = 1;
}
static const char NO_SINK[] =
    "the only sound output is PulseAudio's stand-in (auto_null), which goes away as soon as the voice's own is made: give "
    "this computer an output, e.g. pactl load-module module-null-sink sink_name=desktop";

static void on_exists(pa_context *c, const pa_source_info *i, int eol, void *arg) {
  (void)c;
  if (!eol && i) *(int *)arg = 1;
}
static int set_default_source(const char *name) {
  int there = 0;
  wait_op(pa_context_get_source_info_by_name(ctx, name, on_exists, &there));
  return there && DO(pa_context_set_default_source(ctx, name, on_success, NULL));
}

// ---- the modules of lines, dead ones and this one's

typedef struct {
  char tags[64][64];
  int ntags;
} Tags;
typedef struct {
  uint32_t index;
  char tag[64];
} Module;
typedef struct {
  Module m[64];
  int n;
} Modules;

static void on_client(pa_context *c, const pa_client_info *i, int eol, void *arg) {
  (void)c;
  Tags *t = arg;
  const char *v = eol ? NULL : pa_proplist_gets(i->proplist, TAG_KEY);
  if (v && t->ntags < 64) snprintf(t->tags[t->ntags++], 64, "%s", v);
}
static void on_module(pa_context *c, const pa_module_info *i, int eol, void *arg) {
  (void)c;
  Modules *ms = arg;
  // ours by its names and its tag, both: never a module somebody else made
  if (eol || !i->argument || ms->n == 64) return;
  if (!strstr(i->argument, "sink_name=" SINK_NAME) && !strstr(i->argument, "source_name=" SOURCE_NAME)) return;
  const char *t = strstr(i->argument, TAG_KEY "=");
  if (!t) return;
  Module *m = &ms->m[ms->n++];
  m->index = i->index;
  t += strlen(TAG_KEY "=");
  size_t n = strspn(t, "0123456789abcdef-");
  snprintf(m->tag, sizeof m->tag, "%.*s", (int)(n < 63 ? n : 63), t);
}

/**
 * The modules of lines whose helper is gone (and this one's, when `own`: it ends) unloaded, and the default source from
 * before them put back. 1: a line that lives has the microphone (nothing of it is touched).
 */
static int clean_up(int own) {
  Tags *live = need(calloc(1, sizeof *live));
  Modules *ms = need(calloc(1, sizeof *ms));
  int taken = 0;
  if (!wait_op(pa_context_get_client_info_list(ctx, on_client, live)) || !wait_op(pa_context_get_module_info_list(ctx, on_module, ms))) {
    free(live), free(ms);
    return 0;
  }
#define LIVES(t) ({ int l = 0; for (int k = 0; k < live->ntags; k++) l |= !strcmp(live->tags[k], (t)); l && !(own && !strcmp((t), tag)); })
  char was_tag[NAME_MAX_] = "", was[NAME_MAX_] = "";
  FILE *f = state_file ? fopen(state_file, "r") : NULL;
  if (f) {
    if (fgets(was_tag, sizeof was_tag, f) && fgets(was, sizeof was, f)) was[strcspn(was, "\n")] = 0;
    was_tag[strcspn(was_tag, "\n")] = 0;
    fclose(f);
  }
  for (int i = 0; i < ms->n; i++)
    if (LIVES(ms->m[i].tag)) taken = 1;
  if (f && !LIVES(was_tag)) {
    // only while the default is still the line's: another one somebody chose is theirs
    Server s;
    if (*was && get_server(&s) && !strcmp(s.source, SOURCE_NAME) && set_default_source(was)) logf_("the default source is %s again", was);
    unlink(state_file);
  }
  // the remap source before the sink it stands on: the later module first
  for (int i = ms->n - 1; i >= 0; i--)
    if (!LIVES(ms->m[i].tag) && DO(pa_context_unload_module(ctx, ms->m[i].index, on_success, NULL)) && !own) logf_("a dead line's module #%u unloaded", ms->m[i].index);
#undef LIVES
  free(live), free(ms);
  return taken;
}

static void on_index(pa_context *c, uint32_t index, void *arg) {
  (void)c;
  *(uint32_t *)arg = index;
}
static int load_module(const char *name, const char *args) {
  uint32_t index = PA_INVALID_INDEX;
  return wait_op(pa_context_load_module(ctx, name, args, on_index, &index)) && index != PA_INVALID_INDEX;
}

// ---- speaking: the voice into the null sink

typedef struct {
  uint64_t at;
  double id;
} Mark;

static struct {
  pa_stream *stream;
  float *queue; /* a ring of two minutes */
  size_t cap, head, len;
  uint64_t enqueued, consumed;
  Mark *marks;
  size_t nmarks, marks_cap;
  double source_rate, position;
  float last;
  uint8_t carry;
  int carried;
} voice = {.source_rate = 16000, .cap = RATE * 120};

static void say_marked(double id) {
  buf_t b = {0};
  buf_str(&b, "{\"t\":\"marked\",\"id\":"), buf_num(&b, id), buf_str(&b, "}");
  send_json(&b);
}

/** The marks everything before which was played (all of them after a clear), answered. */
static void answer_marks(void) {
  size_t k = 0;
  while (k < voice.nmarks && voice.marks[k].at <= voice.consumed) say_marked(voice.marks[k++].id);
  if (k) memmove(voice.marks, voice.marks + k, sizeof *voice.marks * (voice.nmarks - k)), voice.nmarks -= k;
}

/** PulseAudio wants `bytes` more: the voice, then silence (the stream never runs dry, so its delay stays the same). */
static void voice_fill(pa_stream *s, size_t bytes, void *arg) {
  (void)arg;
  float chunk[1024];
  for (size_t n = bytes / sizeof *chunk; n;) {
    size_t k = n < 1024 ? n : 1024;
    for (size_t i = 0; i < k; i++) {
      chunk[i] = 0;
      if (!voice.len) continue;
      chunk[i] = voice.queue[voice.head];
      voice.head = (voice.head + 1) % voice.cap, voice.len--, voice.consumed++;
    }
    if (pa_stream_write(s, chunk, k * sizeof *chunk, NULL, 0, PA_SEEK_RELATIVE) < 0) return;
    n -= k;
  }
  answer_marks();
}

static void voice_rate(double hz) {
  if (hz >= 8000 && hz <= 48000) voice.source_rate = hz, voice.position = 0, voice.last = 0, voice.carried = 0;
}

/** s16le mono at the rate last named, resampled (linear) to 48 kHz and queued. */
static void voice_enqueue(const uint8_t *pcm, size_t bytes) {
  if (!voice.stream || !bytes) return;
  // a frame may end in the middle of a sample
  uint8_t *joined = NULL;
  if (voice.carried) {
    joined = need(malloc(bytes + 1));
    joined[0] = voice.carry;
    memcpy(joined + 1, pcm, bytes);
    pcm = joined, bytes++;
  }
  voice.carried = bytes & 1;
  if (voice.carried) voice.carry = pcm[bytes - 1];
  long n = (long)(bytes / 2);
  if (n) {
    double step = voice.source_rate / RATE, p = voice.position;
#define S16(k) ((float)(int16_t)(pcm[(k) * 2] | pcm[(k) * 2 + 1] << 8) / 32768.0f)
    // output samples at p (in input samples; -1 … 0 is between the last chunk's last sample and this one's first)
    for (; p < (double)(n - 1) - 1e-9; p += step) {
      long i = (long)floor(p);
      float a = i < 0 ? voice.last : S16(i), b = S16(i + 1);
      if (voice.len == voice.cap) continue;
      voice.queue[(voice.head + voice.len++) % voice.cap] = a + (b - a) * (float)(p - (double)i);
      voice.enqueued++;
    }
    voice.position = fmax(-1, p - (double)n);
    voice.last = S16(n - 1);
#undef S16
  }
  free(joined);
}

static void voice_mark(double id) {
  if (voice.nmarks == voice.marks_cap) voice.marks = need(realloc(voice.marks, sizeof *voice.marks * (voice.marks_cap = voice.marks_cap ? voice.marks_cap * 2 : 64)));
  voice.marks[voice.nmarks++] = (Mark){voice.enqueued, id};
  answer_marks();
}

static void voice_clear(void) {
  voice.head = voice.len = 0;
  voice.consumed = voice.enqueued;
  voice.position = 0, voice.last = 0, voice.carried = 0;
  // what PulseAudio already has of it goes too
  pa_operation *op = voice.stream ? pa_stream_flush(voice.stream, NULL, NULL) : NULL;
  if (op) pa_operation_unref(op);
  answer_marks();
}

static int stream_ready(pa_stream *s) {
  pa_usec_t until = pa_rtclock_now() + 2000000;
  while (pa_stream_get_state(s) == PA_STREAM_CREATING && !deadline_passed(until)) turn(50);
  return pa_stream_get_state(s) == PA_STREAM_READY;
}

static void on_voice_state(pa_stream *s, void *arg) {
  (void)arg;
  if (!PA_STREAM_IS_GOOD(pa_stream_get_state(s))) break_line("the voice's microphone went away");
}

static char mic_label[NAME_MAX_], default_before[NAME_MAX_];
static uint32_t mic_index = PA_INVALID_INDEX;
static void on_mic(pa_context *c, const pa_source_info *i, int eol, void *arg) {
  (void)c, (void)arg;
  if (eol) return;
  mic_index = i->index;
  copy_name(mic_label, i->description);
}

/** Whether a stream is the app's. */
static int stream_is_app(const pa_proplist *p) {
  const char *pid = pa_proplist_gets(p, PA_PROP_APPLICATION_PROCESS_ID);
  Proc *proc = pid ? proc_of(atoi(pid)) : NULL;
  if (pid && atoi(pid) == (int)getpid()) return 0;
  if (proc && proc->in) return 1;
  if (!line_app) return 0;
  static const char *const keys[] = {PA_PROP_APPLICATION_PROCESS_BINARY, PA_PROP_APPLICATION_ID, PA_PROP_APPLICATION_NAME};
  for (int i = 0; i < 3; i++) {
    const char *v = pa_proplist_gets(p, keys[i]);
    if (v && is_app_name(v)) return 1;
  }
  return 0;
}

/** The recordings of others from before the line, which stay where they were (`back`: already put back once). */
static struct {
  uint32_t output, source;
  int back;
} * others;
static int nothers;

static void on_other(pa_context *c, const pa_source_output_info *i, int eol, void *arg) {
  (void)c, (void)arg;
  if (eol) return;
  // without an app to know, only the server's own (`/audio`'s): any other may be the one the voice is for
  const char *name = pa_proplist_gets(i->proplist, PA_PROP_APPLICATION_NAME);
  if (hearing ? stream_is_app(i->proplist) : !name || strcmp(name, "yoyo-linux")) return;
  others = need(realloc(others, sizeof *others * (size_t)(nothers + 1)));
  others[nothers].output = i->index, others[nothers].source = i->source, others[nothers++].back = 0;
}

/** The virtual microphone made, fed and the default source; NULL, or why not (`*status`). */
static const char *mic_open(int *status) {
  static char why[600];
  *status = 503;
  if (clean_up(0)) return *status = 409, "another voice line has the microphone";
  int real = 0;
  Server was;
  if (!wait_op(pa_context_get_sink_info_list(ctx, on_real_sink, &real)) || !get_server(&was)) return "PulseAudio does not answer";
  if (!real) return NO_SINK;
  copy_name(default_before, was.source);
  FILE *f = state_file ? fopen(state_file, "w") : NULL;
  if (f) fprintf(f, "%s\n%s\n", tag, was.source), fclose(f);
  else if (state_file) logf_("the state file %s cannot be written (%s): a line that dies leaves the default source to PulseAudio", state_file, strerror(errno));
  char args[700];
  snprintf(args, sizeof args, "sink_name=" SINK_NAME " format=float32le rate=%d channels=1 channel_map=mono sink_properties=\"device.description='Yoyo Voice' " TAG_KEY "=%s\"", RATE, tag);
  if (!load_module("module-null-sink", args)) goto module;
  snprintf(args, sizeof args,
           "source_name=" SOURCE_NAME " master=" SINK_NAME ".monitor remix=no channels=1 channel_map=mono master_channel_map=mono "
           "source_properties=\"device.description='" MIC_LABEL "' device.icon_name=audio-input-microphone " TAG_KEY "=%s\"", tag);
  if (!load_module("module-remap-source", args)) goto module;
  // a server that makes every new output the default one (module-switch-on-connect)
  Server now;
  if (get_server(&now) && !strcmp(now.sink, SINK_NAME) && *was.sink) DO(pa_context_set_default_sink(ctx, was.sink, on_success, NULL));
  if (!wait_op(pa_context_get_source_info_by_name(ctx, SOURCE_NAME, on_mic, NULL)) || mic_index == PA_INVALID_INDEX) return "the voice's microphone was made and is not there";
  // PulseAudio remembers a device's volume by its name
  pa_cvolume full;
  pa_cvolume_set(&full, 1, PA_VOLUME_NORM);
  DO(pa_context_set_source_mute_by_name(ctx, SOURCE_NAME, 0, on_success, NULL));
  DO(pa_context_set_source_volume_by_name(ctx, SOURCE_NAME, &full, on_success, NULL));

  pa_sample_spec ss = {.format = PA_SAMPLE_FLOAT32NE, .rate = RATE, .channels = 1};
  pa_buffer_attr attr = {.maxlength = (uint32_t)-1, .tlength = RATE / 25 * sizeof(float), .prebuf = 0, .minreq = RATE / 100 * sizeof(float), .fragsize = (uint32_t)-1};
  // PipeWire's own streams drop out at 40 ms where it has no realtime threads (a container)
  if (strstr(was.name, "PipeWire")) attr.tlength *= 2;
  voice.queue = need(malloc(sizeof(float) * voice.cap));
  voice.stream = need(pa_stream_new(ctx, "voice", &ss, NULL));
  pa_stream_set_write_callback(voice.stream, voice_fill, NULL);
  if (pa_stream_connect_playback(voice.stream, SINK_NAME, &attr, PA_STREAM_ADJUST_LATENCY | PA_STREAM_DONT_MOVE | PA_STREAM_START_UNMUTED, &full, NULL) < 0 || !stream_ready(voice.stream)) {
    snprintf(why, sizeof why, "the voice's microphone cannot be fed: %s", pa_strerror(pa_context_errno(ctx)));
    return why;
  }
  pa_stream_set_state_callback(voice.stream, on_voice_state, NULL);
  // a null sink starts with a block of 2 s, whatever its streams ask for afterwards: its clock started again, with the
  // voice's 40 ms now (else the first voice, and every recording of it, comes up to 2 s late)
  DO(pa_context_suspend_sink_by_name(ctx, SINK_NAME, 1, on_success, NULL));
  DO(pa_context_suspend_sink_by_name(ctx, SINK_NAME, 0, on_success, NULL));
  wait_op(pa_context_get_source_output_info_list(ctx, on_other, NULL));
  if (!DO(pa_context_set_default_source(ctx, SOURCE_NAME, on_success, NULL))) return "the voice's microphone cannot be made the default source";
  return NULL;
module:
  snprintf(why, sizeof why, "PulseAudio makes no virtual microphone (module-null-sink, module-remap-source): %s", pa_strerror(pa_context_errno(ctx)));
  return why;
}

// ---- hearing: a record stream on each of the app's playing streams

static int hear_rate = 16000;
#define FRAME (hear_rate / 50)

typedef struct Ear {
  uint32_t input;
  pa_stream *stream;
  int16_t *ring; /* half a second */
  int head, len, playing, seen;
  struct Ear *next;
} Ear;
static Ear *ears;

static void on_heard(pa_stream *s, size_t bytes, void *arg) {
  (void)bytes;
  Ear *e = arg;
  int cap = hear_rate / 2;
  const void *p;
  size_t n;
  while (pa_stream_readable_size(s) > 0 && pa_stream_peek(s, &p, &n) == 0 && n) {
    for (size_t i = 0; i < n / 2; i++) {
      if (e->len == cap) e->head = (e->head + 1) % cap, e->len--;
      e->ring[(e->head + e->len++) % cap] = p ? ((const int16_t *)p)[i] : 0;
    }
    pa_stream_drop(s);
  }
}

static void ear_free(Ear *e) {
  pa_stream_set_read_callback(e->stream, NULL, NULL);
  if (PA_STREAM_IS_GOOD(pa_stream_get_state(e->stream))) pa_stream_disconnect(e->stream);
  pa_stream_unref(e->stream);
  free(e->ring), free(e);
}

static void ear_new(uint32_t input) {
  pa_sample_spec ss = {.format = PA_SAMPLE_S16LE, .rate = (uint32_t)hear_rate, .channels = 1};
  pa_buffer_attr attr = {.maxlength = (uint32_t)-1, .tlength = (uint32_t)-1, .prebuf = (uint32_t)-1, .minreq = (uint32_t)-1, .fragsize = (uint32_t)FRAME * 2};
  pa_stream *s = pa_stream_new(ctx, "hearing an app", &ss, NULL);
  if (!s) return;
  Ear *e = need(calloc(1, sizeof *e));
  e->input = input, e->stream = s, e->seen = 1;
  e->ring = need(malloc(sizeof *e->ring * (size_t)(hear_rate / 2)));
  pa_stream_set_read_callback(s, on_heard, e);
  // no device: the monitor of the sink the stream plays on
  if (pa_stream_set_monitor_stream(s, input) < 0 || pa_stream_connect_record(s, NULL, &attr, PA_STREAM_ADJUST_LATENCY | PA_STREAM_DONT_INHIBIT_AUTO_SUSPEND) < 0) return ear_free(e);
  e->next = ears, ears = e;
  logf_("hearing stream #%u", input);
}

/** 20 ms of `e` added into `mix`: once 60 ms are there (its chunks come unevenly), until it runs dry. */
static void ear_take(Ear *e, int *mix) {
  int cap = hear_rate / 2;
  if (!e->playing && e->len >= FRAME * 3) e->playing = 1;
  if (!e->playing) return;
  // two clocks: more than 200 ms behind loses the oldest
  int late = e->len > FRAME * 10 ? e->len - FRAME * 3 : 0;
  e->head = (e->head + late) % cap, e->len -= late;
  int k = e->len < FRAME ? e->len : FRAME;
  for (int i = 0; i < k; i++) mix[i] += e->ring[(e->head + i) % cap];
  e->head = (e->head + k) % cap, e->len -= k;
  if (k < FRAME) e->playing = 0;
}

static pa_usec_t tick_at;
static void on_tick(pa_mainloop_api *a, pa_time_event *ev, const struct timeval *tv, void *arg) {
  (void)a, (void)tv, (void)arg;
  static int mix[960];
  static int16_t pcm[960];
  pa_usec_t now = pa_rtclock_now();
  if (now > tick_at + 500000) tick_at = now;  // asleep for a while: no burst to catch up
  for (; tick_at <= now; tick_at += TICK_US) {
    memset(mix, 0, sizeof mix);
    for (Ear *e = ears; e; e = e->next) ear_take(e, mix);
    for (int i = 0; i < FRAME; i++) pcm[i] = (int16_t)(mix[i] > 32767 ? 32767 : mix[i] < -32768 ? -32768 : mix[i]);
    send_frame(2, pcm, (size_t)FRAME * 2);
  }
  pa_context_rttime_restart(ctx, ev, tick_at);
}

// ---- the app's streams, looked at every 0.5 s and when PulseAudio says one came, went or changed

typedef struct {
  uint32_t index, device;
  int app, corked;
} Stream;
typedef struct {
  uint32_t index;
  int monitor, ours;
  char name[NAME_MAX_], label[NAME_MAX_];
} Source;
/** A recording moved to the line's microphone, and where it was. */
typedef struct {
  uint32_t output;
  char from[NAME_MAX_];
  int tries, failed;
  pa_usec_t at; /* the last try */
} Move;

static Stream *inputs, *outputs;
static int ninputs, noutputs, inputs_cap, outputs_cap;
static Source *sources;
static int nsources, sources_cap;
static Move *moves;
static int nmoves;
static uint32_t own_sink = PA_INVALID_INDEX, other_sink;
static int speaking, scanning, scan_again, app_procs;
static pa_time_event *scan_event;
static pa_usec_t windows_at;

#define PUSH(list, n, cap) (n == cap ? (void)(list = need(realloc(list, sizeof *list * (size_t)(cap = cap ? cap * 2 : 32)))) : (void)0, &list[n++])

static void on_scan_sink(pa_context *c, const pa_sink_info *i, int eol, void *arg) {
  (void)c, (void)arg;
  if (eol) return;
  if (!strcmp(i->name, SINK_NAME)) own_sink = i->index;
  else other_sink = i->index;
}
static void on_scan_source(pa_context *c, const pa_source_info *i, int eol, void *arg) {
  (void)c, (void)arg;
  if (eol) return;
  Source *s = PUSH(sources, nsources, sources_cap);
  s->index = i->index, s->monitor = i->monitor_of_sink != PA_INVALID_INDEX, s->ours = !strcmp(i->name, SOURCE_NAME);
  copy_name(s->name, i->name), copy_name(s->label, i->description && *i->description ? i->description : i->name);
}
static void on_scan_input(pa_context *c, const pa_sink_input_info *i, int eol, void *arg) {
  (void)c, (void)arg;
  if (eol) return;
  const char *pid = pa_proplist_gets(i->proplist, PA_PROP_APPLICATION_PROCESS_ID);
  if (pid && atoi(pid) == (int)getpid()) return;
  Stream *s = PUSH(inputs, ninputs, inputs_cap);
  *s = (Stream){i->index, i->sink, hearing && stream_is_app(i->proplist), i->corked};
}
static void on_scan_output(pa_context *c, const pa_source_output_info *i, int eol, void *arg);

static void scan_soon(pa_usec_t us) {
  if (scanning) scan_again = 1;
  else if (scan_event) pa_context_rttime_restart(ctx, scan_event, pa_rtclock_now() + us);
}

static void forget(pa_operation *op) {
  if (op) pa_operation_unref(op);
}

static void on_moved(pa_context *c, int success, void *arg) {
  uint32_t output = (uint32_t)(uintptr_t)arg;
  int again = success;  // a failure is said at once; tried again with every scan
  for (int i = 0; !success && i < nmoves; i++)
    if (moves[i].output == output && !moves[i].failed++) again = 1, logf_("recording #%u cannot be moved to the line's microphone: %s", output, pa_strerror(pa_context_errno(c)));
  if (again) scan_soon(SOON_US);
}

static const Source *source_of(uint32_t index) {
  for (int i = 0; i < nsources; i++)
    if (sources[i].index == index) return &sources[i];
  return NULL;
}

/**
 * The app's recordings that are not on the line's microphone go there. One of a monitor (the computer's own sound) stays
 * when the app also records a microphone: it shares that sound. Whether any is on its way now.
 */
static int move_recordings(void) {
  int mics = 0, moving = 0;
  for (int i = 0; i < noutputs; i++) {
    const Source *s = source_of(outputs[i].device);
    mics += s && !s->monitor;
  }
  for (int i = 0; i < noutputs; i++) {
    const Source *s = source_of(outputs[i].device);
    Move *m = NULL;
    for (int k = 0; k < nmoves; k++)
      if (moves[k].output == outputs[i].index) m = &moves[k];
    if (!s || s->ours || (s->monitor && mics)) continue;
    if (!m) {
      moves = need(realloc(moves, sizeof *moves * (size_t)(nmoves + 1)));
      m = &moves[nmoves++];
      *m = (Move){.output = outputs[i].index};
      copy_name(m->from, s->name);
      logf_("the app records %s: moved to the line's microphone", s->name);
    }
    if (m->tries && !m->failed && !deadline_passed(m->at + MOVE_US)) {
      moving = 1;
      continue;
    }
    // somebody puts it back every time: the user, or PipeWire (a recording of a monitor the app named itself); said as it is
    if (m->tries == MOVE_TRIES) {
      m->tries++;
      logf_("the app's recording of %s does not stay on the line's microphone: left there", s->name);
    }
    if (m->tries > MOVE_TRIES) continue;
    m->tries++, m->at = pa_rtclock_now();
    moving |= !m->failed;
    forget(pa_context_move_source_output_by_name(ctx, outputs[i].index, SOURCE_NAME, on_moved, (void *)(uintptr_t)outputs[i].index));
  }
  return moving;
}

/** {"t":"recording"} when whether (or from where) the app records changed. */
static void say_recording(void) {
  static int said = -1, said_ours;
  static char said_label[NAME_MAX_];
  const Source *on = NULL;
  for (int i = 0; i < noutputs; i++) {
    const Source *s = outputs[i].corked ? NULL : source_of(outputs[i].device);
    if (s && (!on || (s->ours && !on->ours) || (on->monitor && !s->monitor))) on = s;
  }
  if (said == (on != NULL) && (!on || (said_ours == on->ours && !strcmp(said_label, on->label)))) return;
  said = on != NULL, said_ours = on && on->ours;
  copy_name(said_label, on ? on->label : "");
  buf_t b = {0};
  buf_str(&b, on ? "{\"t\":\"recording\",\"on\":true,\"device\":" : "{\"t\":\"recording\",\"on\":false,\"device\":null");
  if (on) buf_json(&b, on->label);
  buf_str(&b, said_ours ? ",\"ours\":true}" : ",\"ours\":false}");
  send_json(&b);
  logf_(on ? "the app records %s%s" : "the app records no microphone", on ? on->label : "", said_ours ? " (the line's)" : "");
}

/** The lists are in (the source outputs' was the last asked for): the line follows them. */
static void scanned(void) {
  scanning = 0;
  if (speaking && (own_sink == PA_INVALID_INDEX || !source_of(mic_index))) return break_line("the voice's microphone was removed");
  // somebody's sound must never go into the microphone (an output unplugged: PulseAudio moves its streams to what is left)
  for (int i = 0; speaking && i < ninputs; i++) {
    if (inputs[i].device != own_sink) continue;
    if (other_sink == PA_INVALID_INDEX) return break_line("this computer has no sound output any more");
    forget(pa_context_move_sink_input_by_index(ctx, inputs[i].index, other_sink, NULL, NULL));
  }
  if (hearing) {
    for (Ear *e = ears; e; e = e->next) e->seen = 0;
    for (int i = 0; i < ninputs; i++) {
      if (!inputs[i].app) continue;
      Ear *e = ears;
      while (e && e->input != inputs[i].index) e = e->next;
      if (e) e->seen = 1;
      else ear_new(inputs[i].index);
    }
    // a stream moved to another output ends its ear: made again at the next look
    for (Ear **pp = &ears; *pp;) {
      Ear *e = *pp;
      if (e->seen && PA_STREAM_IS_GOOD(pa_stream_get_state(e->stream))) pp = &e->next;
      else *pp = e->next, ear_free(e), scan_again = 1;
    }
    // said once the move is done (it is the line's microphone then)
    if (!speaking || !move_recordings()) say_recording();
    static int said_gone;
    if (app_procs) said_gone = 0;
    else if (!said_gone) {
      said_gone = 1;
      buf_t b = {0};
      buf_str(&b, "{\"t\":\"gone\"}");
      send_json(&b);
      logf_("the app has no process any more");
    }
  }
  int again = scan_again;
  scan_again = 0;
  scan_soon(again ? SOON_US : SCAN_US);
}

static void on_scan_output(pa_context *c, const pa_source_output_info *i, int eol, void *arg) {
  (void)c, (void)arg;
  if (eol) return scanned();
  for (int k = 0; i->source == mic_index && k < nothers; k++)
    if (others[k].output == i->index && !others[k].back) others[k].back = 1, forget(pa_context_move_source_output_by_index(ctx, i->index, others[k].source, NULL, NULL));
  if (hearing && stream_is_app(i->proplist)) *PUSH(outputs, noutputs, outputs_cap) = (Stream){i->index, i->source, 1, i->corked};
}

static void on_windows(pa_mainloop_api *a, pa_io_event *ev, int fd, pa_io_event_flags_t f, void *arg) {
  (void)fd, (void)f, (void)arg;
  if (windows_read()) a->io_free(ev);
}

static void on_scan(pa_mainloop_api *a, pa_time_event *ev, const struct timeval *tv, void *arg) {
  (void)ev, (void)tv, (void)arg;
  scanning = 1, scan_again = 0;
  if (hearing) {
    if (line_app && windows_fd < 0 && pa_rtclock_now() >= windows_at) {
      windows_at = pa_rtclock_now() + WINDOWS_US;
      windows_start();
      if (windows_fd >= 0) a->io_new(a, windows_fd, PA_IO_EVENT_INPUT, on_windows, NULL);
    }
    app_procs = read_procs();
  }
  ninputs = noutputs = nsources = 0;
  own_sink = other_sink = PA_INVALID_INDEX;
  forget(pa_context_get_sink_info_list(ctx, on_scan_sink, NULL));
  forget(pa_context_get_source_info_list(ctx, on_scan_source, NULL));
  forget(pa_context_get_sink_input_info_list(ctx, on_scan_input, NULL));
  pa_operation *last = pa_context_get_source_output_info_list(ctx, on_scan_output, NULL);
  if (!last) break_line("PulseAudio went away");
  forget(last);
}

static void on_event(pa_context *c, pa_subscription_event_type_t t, uint32_t index, void *arg) {
  (void)c, (void)index, (void)arg;
  // only what may change the line's streams; the timer sees the rest
  if ((t & PA_SUBSCRIPTION_EVENT_TYPE_MASK) != PA_SUBSCRIPTION_EVENT_REMOVE || (t & PA_SUBSCRIPTION_EVENT_FACILITY_MASK) == PA_SUBSCRIPTION_EVENT_SOURCE_OUTPUT) scan_soon(SOON_US);
}

// ---- the line

static void on_context_state(pa_context *c, void *arg) {
  (void)arg;
  if (!PA_CONTEXT_IS_GOOD(pa_context_get_state(c))) break_line("PulseAudio went away");
}

static void on_stdin(pa_mainloop_api *a, pa_io_event *ev, int fd, pa_io_event_flags_t f, void *arg) {
  (void)a, (void)ev, (void)f, (void)arg;
  static buf_t in;
  char b[65536];
  ssize_t n = read(fd, b, sizeof b);
  if (n < 0 && (errno == EINTR || errno == EAGAIN)) return;
  if (n <= 0) {
    quit = 1;
    return;
  }
  buf_add(&in, b, (size_t)n);
  size_t at = 0;
  while (in.n - at >= 5) {
    const uint8_t *h = (const uint8_t *)in.p + at;
    size_t len = (size_t)h[1] << 24 | (size_t)h[2] << 16 | (size_t)h[3] << 8 | h[4];
    if (len > (4u << 20) + 64) return break_line("a frame too long");
    if (in.n - at < 5 + len) break;
    if (h[0] == 2) voice_enqueue(h + 5, len);
    else if (h[0] == 1) {
      char *j = strndup((const char *)h + 5, len);
      if (json_is(need(j), "t", "rate")) voice_rate(json_number(j, "hz"));
      else if (json_is(j, "t", "mark") && voice.stream) voice_mark(json_number(j, "id"));
      else if (json_is(j, "t", "clear")) voice_clear();
      free(j);
    }
    at += 5 + len;
  }
  memmove(in.p, in.p + at, in.n - at);
  in.n -= at;
}

static void on_stdout(pa_mainloop_api *a, pa_io_event *ev, int fd, pa_io_event_flags_t f, void *arg) {
  (void)a, (void)ev, (void)fd, (void)f, (void)arg;
  flush_out();
}

/** Opens the line: `ready` sent (1), or an `error` (0). */
static int open_line(int want_mic) {
  char msg[600];
  if (!pulse_connect(want_mic ? tag : NULL)) {
    snprintf(msg, sizeof msg, "no PulseAudio here (nor PipeWire's PulseAudio server): %s", pa_strerror(pa_context_errno(ctx)));
    return send_error(503, msg);
  }
  if (hearing) {
    if (line_app) {
      pa_usec_t until = pa_rtclock_now() + 2000000;
      for (windows_start(); windows_fd >= 0 && !quit && !deadline_passed(until);) {
        struct pollfd fd = {.fd = windows_fd, .events = POLLIN};
        if (poll(&fd, 1, 100) > 0) windows_read();
      }
      if (windows_fd >= 0) kill(windows_child, SIGKILL), close(windows_fd), windows_fd = -1, waitpid(windows_child, NULL, 0);
      windows_at = pa_rtclock_now() + WINDOWS_US;
    }
    app_procs = read_procs();
    if (!app_procs) {
      if (line_pid) snprintf(msg, sizeof msg, "no process %d", line_pid);
      else snprintf(msg, sizeof msg, "no running app is called %s", line_app);
      return send_error(404, msg);
    }
  }
  if (want_mic) {
    int status;
    const char *why = mic_open(&status);
    if (why) return send_error(status, why);
    speaking = 1;
  }
  buf_t b = {0};
  buf_str(&b, "{\"t\":\"ready\",\"app\":");
  if (hearing) {
    char id[4096] = "";
    copy_name(id, nwindow_pids ? window_class : "");
    buf_t pids = {0};
    for (int i = 0; i < nprocs; i++) {
      if (!is_root(&procs[i])) continue;
      if (!*id) proc_exe(procs[i].pid, id, sizeof id);
      if (!*id) proc_text(procs[i].pid, "comm", id, sizeof id), id[strcspn(id, "\n")] = 0;
      if (pids.n) buf_str(&pids, ",");
      buf_num(&pids, procs[i].pid);
    }
    char *slash = strrchr(id, '/');
    buf_str(&b, "{\"id\":"), buf_json(&b, slash ? slash + 1 : id), buf_str(&b, ",\"pids\":[");
    buf_add(&b, pids.p, pids.n), buf_str(&b, "]}");
    free(pids.p);
  } else buf_str(&b, "null");
  buf_str(&b, ",\"mic\":");
  if (want_mic) buf_str(&b, "{\"device\":"), buf_json(&b, mic_label), buf_str(&b, ",\"uid\":\"" SOURCE_NAME "\",\"fed\":true}");
  else buf_str(&b, "null");
  buf_str(&b, "}");
  send_json(&b);
  return 1;
}

static void on_output_there(pa_context *c, const pa_source_output_info *i, int eol, void *arg) {
  (void)c;
  if (!eol && i->source == mic_index) *(int *)arg = 1;
}

/** The end: the recordings moved here go back to where they were, then the modules and the default source. */
static void close_line(void) {
  if (pa_context_get_state(ctx) != PA_CONTEXT_READY) return;
  pa_context_set_subscribe_callback(ctx, NULL, NULL);
  pa_context_set_state_callback(ctx, NULL, NULL);
  if (voice.stream) pa_stream_set_state_callback(voice.stream, NULL, NULL);
  // one that was on the default source follows the default (moved, PulseAudio would pin the app to that device)
  for (int i = 0; i < nmoves; i++) {
    int there = 0;
    if (!strcmp(moves[i].from, default_before) || !wait_op(pa_context_get_source_output_info(ctx, moves[i].output, on_output_there, &there)) || !there) continue;
    DO(pa_context_move_source_output_by_name(ctx, moves[i].output, moves[i].from, on_success, NULL));
  }
  clean_up(1);
}

static int serve(int want_mic) {
  snprintf(tag, sizeof tag, "%x-%llx", (unsigned)getpid(), (unsigned long long)time(NULL));
  fcntl(1, F_SETFL, fcntl(1, F_GETFL) | O_NONBLOCK);
  int ok = open_line(want_mic);
  if (ok) {
    pa_context_set_state_callback(ctx, on_context_state, NULL);
    out_event = api->io_new(api, 1, out.n ? PA_IO_EVENT_OUTPUT : PA_IO_EVENT_NULL, on_stdout, NULL);
    api->io_new(api, 0, PA_IO_EVENT_INPUT, on_stdin, NULL);
    if (hearing) tick_at = pa_rtclock_now() + TICK_US, pa_context_rttime_new(ctx, tick_at, on_tick, NULL);
    pa_context_set_subscribe_callback(ctx, on_event, NULL);
    forget(pa_context_subscribe(ctx, PA_SUBSCRIPTION_MASK_SINK_INPUT | PA_SUBSCRIPTION_MASK_SOURCE_OUTPUT, NULL, NULL));
    scan_event = pa_context_rttime_new(ctx, pa_rtclock_now(), on_scan, NULL);
    while (!quit) turn(500);
    if (*broken) logf_("%s: the line ends", broken), send_error(0, broken);
  }
  close_line();
  drain_out(500);
  return ok && !*broken ? 0 : 1;
}

static int probe(const char *known) {
  Server s;
  int hear = pulse_connect(NULL) && get_server(&s), mic = 0;
  char cookie[16] = "";
  if (hear) {
    snprintf(cookie, sizeof cookie, "%08x", s.cookie);
    int real = 0;
    wait_op(pa_context_get_sink_info_list(ctx, on_real_sink, &real));
    // PipeWire's server makes what it is asked to; PulseAudio may be told not to load modules, and says so only to a load
    // (this one names a master that isn't there: past that check it fails)
    if (real && (strstr(s.name, "PipeWire") || (known && !strcmp(known, cookie)))) mic = 1;
    else if (real) mic = !load_module("module-remap-source", "source_name=yoyo_voice_probe master=yoyo_voice_none") && pa_context_errno(ctx) == PA_ERR_MODINITFAILED;
  }
  printf("{\"loopback\":%s,\"cable\":%s,\"server\":\"%s\"}\n", hear ? "true" : "false", mic ? "true" : "false", cookie);
  return fflush(stdout) == 0 ? 0 : 1;
}

static void on_signal(int sig) {
  (void)sig;
  quit = 1;
}

int main(int argc, char **argv) {
  const char *mode = "", *known = NULL;
  int want_mic = 0;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--app") && i + 1 < argc) line_app = argv[++i];
    else if (!strcmp(argv[i], "--pid") && i + 1 < argc) line_pid = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--mic")) want_mic = 1;
    else if (!strcmp(argv[i], "--hear") && i + 1 < argc) hear_rate = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--state") && i + 1 < argc) state_file = argv[++i];
    else if (!strcmp(argv[i], "--server") && i + 1 < argc) known = argv[++i];
    else if (!strcmp(argv[i], "--restore") || !strcmp(argv[i], "--probe")) mode = argv[i] + 2;
    else {
      fprintf(stderr, "usage: yoyo-pa-voice [--app <name> | --pid <n>] [--mic] [--hear <hz>] [--state <file>] | --restore [--state <file>] | --probe [--server <cookie>]\n");
      return 2;
    }
  }
  if (hear_rate < 8000 || hear_rate > 48000 || hear_rate % 50) hear_rate = 16000;
  struct sigaction sa = {.sa_handler = on_signal};
  sigaction(SIGTERM, &sa, NULL), sigaction(SIGINT, &sa, NULL), sigaction(SIGHUP, &sa, NULL);
  signal(SIGPIPE, SIG_IGN);
  if (!strcmp(mode, "probe")) return probe(known);
  if (!strcmp(mode, "restore")) return pulse_connect(NULL) ? clean_up(0), 0 : 0;  // no PulseAudio: nothing of ours in it
  hearing = line_app || line_pid;
  if (!hearing && !want_mic) return send_error(400, "nothing to do: --app, --pid or --mic"), 1;
  return serve(want_mic);
}
