// yoyo-winvoice: a voice line on Windows (docs/LOCAL-API.md「语音线路」, linux/voiceline.mjs) — one app's
// sound heard, a synthetic voice spoken into a microphone that app records, and whether the app records a microphone
// now. The server starts one per line (`GET /voice-line` with `app=` or `mic=1`); its stdin / stdout carry the line's
// own frames, `[u8 type][u32 BE length][payload]`, type 1 = JSON, type 2 = PCM s16le mono. The end of stdin ends it.
//
// - **Hearing** (`--app`, or `--pid <n>`: that process instead of an app's): WASAPI process loopback (build 20348 and later) of the app's root processes (those whose
//   executable is the name given, with or without ".exe", or whose file description it is; a root is one whose parent
//   is not the app's) with their children, mixed, at `--hear` Hz mono, 20 ms frames, in real time (silence filled in).
//   The processes are looked for again every second (a helper started later is heard too). Process loopback leaves
//   communications streams out (measured: a stream of `AudioCategory_Communications` is in it neither by pid nor as
//   "everything"), and a call app's voice is likely one: so the room — an endpoint loopback of the default
//   communications playing device — is heard too, and sent while the app's own streams have been silent for 1.5 s.
//   Never the cable's own speaker side (installing VB-CABLE makes it the default communications playing device, and a
//   loopback of it is the line's own voice: an echo, and whoever listens hears themselves): then the room is the
//   default playing device, or there is none.
// - **Speaking** (`--mic`): Windows makes no capture device without a signed kernel driver. The voice is played into
//   the render side of VB-CABLE ("CABLE Input"; the app records "CABLE Output"), which the owner installs (its licence
//   forbids bundling it). The stream is a communications one that opts out of ducking. While the line is open the
//   default recording device (all three roles) is the cable's, through the undocumented IPolicyConfig; the old ones are
//   written to `--state <file>` first and put back at the end — and at the next start of a `--mic` line, or by
//   `--restore`, when a line died without doing it. YOYO_VOICE_MIC / YOYO_VOICE_SPEAKER (a part of a name) pick other
//   endpoints.
// - **Recording** (`--app`): whether one of the app's processes records a microphone (an active capture session on any
//   recording endpoint), looked at every 0.5 s, said at once and on every change. A call app opens it once a call is
//   answered and closes it when the call ends.
//
// stdin (from the server):  {"t":"rate","hz":N}  the rate of the voice that follows (8000…48000; 16000 until one comes)
//                           {"t":"mark","id":N}  answered with {"t":"marked","id":N} once everything before it played
//                           {"t":"clear"}        what is queued is dropped; the marks waiting are answered at once
//                           PCM                  the voice, as fast as it comes (queued, played in real time)
// stdout (to the server):   {"t":"ready","app":{"id":"Zoom","pids":[…]}|null,"mic":{"device":…,"uid":…,"fed":true}|null}
//                           | {"t":"error","error":"…","status":404|503}   first, exactly one of them (exit after an error)
//                           {"t":"recording","on":bool,"device":"…"|null,"ours":bool}   at open and on every change
//                           {"t":"gone"}         the app has no process any more (once; again after it came back)
//                           {"t":"marked","id":N}
//                           PCM                  the app's sound at --hear Hz, 20 ms a frame (with --app)
//
// --probe: {"loopback":bool,"cable":bool} on stdout (the server's /status.features). By hand: --list (the endpoints, the defaults, the cable, process loopback), --restore (the remembered defaults back),
// --tone [--seconds n] (a quiet 440 Hz tone into the cable), --record [--seconds n] (peaks of what the cable's
// microphone side carries). stderr: log lines.
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <initguid.h>
#include <audioclient.h>
#include <audiopolicy.h>
#include <mmdeviceapi.h>
#include <functiondiscoverykeys_devpkey.h>
#include <ksmedia.h>
#include <tlhelp32.h>
#include <timeapi.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "common.h"

// ---- what mingw's headers lack

typedef enum { YV_ACTIVATION_DEFAULT = 0, YV_ACTIVATION_PROCESS_LOOPBACK = 1 } YV_ACTIVATION_TYPE;
typedef enum { YV_LOOPBACK_INCLUDE_TREE = 0, YV_LOOPBACK_EXCLUDE_TREE = 1 } YV_LOOPBACK_MODE;
typedef struct {
  DWORD TargetProcessId;
  YV_LOOPBACK_MODE ProcessLoopbackMode;
} YV_PROCESS_LOOPBACK_PARAMS;
typedef struct {
  YV_ACTIVATION_TYPE ActivationType;
  YV_PROCESS_LOOPBACK_PARAMS ProcessLoopbackParams;
} YV_ACTIVATION_PARAMS;
#define YV_PROCESS_LOOPBACK_DEVICE L"VAD\\Process_Loopback"
#define PROCESS_LOOPBACK_BUILD 20348

// IPolicyConfig (undocumented, Windows 7 and later): the one way to set the default endpoint
DEFINE_GUID(YV_CLSID_PolicyConfigClient, 0x870af99c, 0x171d, 0x4f9e, 0xaf, 0x0d, 0xe6, 0x3d, 0xf4, 0x0c, 0x2b, 0xc9);
DEFINE_GUID(YV_IID_IPolicyConfig, 0xf8679f50, 0x850a, 0x41cf, 0x9c, 0x72, 0x43, 0x0f, 0x29, 0x02, 0x90, 0xc8);
typedef struct PolicyConfig PolicyConfig;
typedef struct {
  HRESULT(STDMETHODCALLTYPE *QueryInterface)(PolicyConfig *, REFIID, void **);
  ULONG(STDMETHODCALLTYPE *AddRef)(PolicyConfig *);
  ULONG(STDMETHODCALLTYPE *Release)(PolicyConfig *);
  void *GetMixFormat, *GetDeviceFormat, *ResetDeviceFormat, *SetDeviceFormat, *GetProcessingPeriod, *SetProcessingPeriod,
      *GetShareMode, *SetShareMode, *GetPropertyValue, *SetPropertyValue;
  HRESULT(STDMETHODCALLTYPE *SetDefaultEndpoint)(PolicyConfig *, LPCWSTR, ERole);
  void *SetEndpointVisibility;
} PolicyConfigVtbl;
struct PolicyConfig {
  const PolicyConfigVtbl *lpVtbl;
};

// ---- small things

static volatile LONG running = 1;

static void logf_(const char *fmt, ...) {
  char buf[1024];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, sizeof buf, fmt, ap);
  va_end(ap);
  fprintf(stderr, "yoyo-winvoice: %s\n", buf);
}

static char *utf8(const wchar_t *w) {
  char *s = w ? utf8_of(w, -1) : NULL;
  return s ? s : _strdup("");
}

static wchar_t *wide(const char *s) {
  wchar_t *w = utf16_of(s, (int)strlen(s), NULL);
  return w ? w : _wcsdup(L"");
}

static void send_json(buf_t *b) {
  record(1, b->p, b->n, NULL, 0);
  free(b->p);
}

static void send_error(int status, const char *message) {
  buf_t b = {0};
  buf_str(&b, "{\"t\":\"error\",\"error\":");
  buf_json(&b, message);
  buf_fmt(&b, ",\"status\":%d}", status);
  send_json(&b);
  logf_("refused (%d): %s", status, message);
}

// A tiny reader for the JSON the server sends (flat objects, known keys): where the value of `key` starts.
static const char *json_key(const char *j, const char *key) {
  char pat[64];
  snprintf(pat, sizeof pat, "\"%s\"", key);
  // a key is followed by a colon (`"t":"rate","hz":…`: a value may look like a key)
  for (const char *p = strstr(j, pat); p; p = strstr(p + 1, pat)) {
    const char *q = p + strlen(pat);
    while (*q == ' ') q++;
    if (*q != ':') continue;
    q++;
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

static double json_number(const char *j, const char *key, double dflt) {
  const char *p = json_key(j, key);
  return p && (*p == '-' || (*p >= '0' && *p <= '9')) ? strtod(p, NULL) : dflt;
}

// ---- endpoints

static IMMDeviceEnumerator *devices;

static wchar_t *prop_string(IMMDevice *d, const PROPERTYKEY *key) {
  IPropertyStore *ps = NULL;
  wchar_t *out = NULL;
  if (SUCCEEDED(IMMDevice_OpenPropertyStore(d, STGM_READ, &ps))) {
    PROPVARIANT v;
    PropVariantInit(&v);
    if (SUCCEEDED(IPropertyStore_GetValue(ps, key, &v)) && v.vt == VT_LPWSTR) out = _wcsdup(v.pwszVal);
    PropVariantClear(&v);
    IPropertyStore_Release(ps);
  }
  return out ? out : _wcsdup(L"");
}

static wchar_t *device_id(IMMDevice *d) {
  LPWSTR id = NULL;
  wchar_t *out = NULL;
  if (SUCCEEDED(IMMDevice_GetId(d, &id))) out = _wcsdup(id), CoTaskMemFree(id);
  return out;
}

static wchar_t *default_id(EDataFlow flow, ERole role) {
  IMMDevice *d = NULL;
  if (FAILED(IMMDeviceEnumerator_GetDefaultAudioEndpoint(devices, flow, role, &d))) return NULL;
  wchar_t *id = device_id(d);
  IMMDevice_Release(d);
  return id;
}

static int contains_ci(const wchar_t *hay, const wchar_t *needle) {
  size_t n = wcslen(needle);
  for (; *hay; hay++)
    if (!_wcsnicmp(hay, needle, n)) return 1;
  return 0;
}

// The microphone side and the speaker side of the virtual cable: by YOYO_VOICE_MIC / YOYO_VOICE_SPEAKER (a part of the
// name), else VB-CABLE's ("CABLE Output", and the cable's render endpoint that is not its 16-channel one). Both or none.
static int find_cable(IMMDevice **mic, IMMDevice **speaker) {
  *mic = *speaker = NULL;
  const char *want_mic = getenv("YOYO_VOICE_MIC"), *want_speaker = getenv("YOYO_VOICE_SPEAKER");
  wchar_t *wm = want_mic && *want_mic ? wide(want_mic) : NULL, *ws = want_speaker && *want_speaker ? wide(want_speaker) : NULL;
  wchar_t *adapter = NULL;
  IMMDeviceCollection *c = NULL;
  UINT n = 0;
  if (SUCCEEDED(IMMDeviceEnumerator_EnumAudioEndpoints(devices, eCapture, DEVICE_STATE_ACTIVE, &c))) {
    IMMDeviceCollection_GetCount(c, &n);
    for (UINT i = 0; i < n && !*mic; i++) {
      IMMDevice *d = NULL;
      if (FAILED(IMMDeviceCollection_Item(c, i, &d))) continue;
      wchar_t *name = prop_string(d, &PKEY_Device_FriendlyName), *iface = prop_string(d, &PKEY_DeviceInterface_FriendlyName);
      int ok = wm ? contains_ci(name, wm) : contains_ci(iface, L"VB-Audio Virtual Cable") && contains_ci(name, L"CABLE Output");
      if (ok) *mic = d, adapter = iface;
      else IMMDevice_Release(d), free(iface);
      free(name);
    }
    IMMDeviceCollection_Release(c);
  }
  if (*mic && SUCCEEDED(IMMDeviceEnumerator_EnumAudioEndpoints(devices, eRender, DEVICE_STATE_ACTIVE, &c))) {
    IMMDeviceCollection_GetCount(c, &n);
    for (UINT i = 0; i < n && !*speaker; i++) {
      IMMDevice *d = NULL;
      if (FAILED(IMMDeviceCollection_Item(c, i, &d))) continue;
      wchar_t *name = prop_string(d, &PKEY_Device_FriendlyName), *iface = prop_string(d, &PKEY_DeviceInterface_FriendlyName);
      int ok = ws ? contains_ci(name, ws) : !wcscmp(iface, adapter) && !contains_ci(name, L"16ch") && !contains_ci(name, L"16 ch");
      if (ok) *speaker = d;
      else IMMDevice_Release(d);
      free(name), free(iface);
    }
    IMMDeviceCollection_Release(c);
  }
  free(adapter), free(wm), free(ws);
  if (*mic && *speaker) return 1;
  if (*mic) IMMDevice_Release(*mic);
  if (*speaker) IMMDevice_Release(*speaker);
  *mic = *speaker = NULL;
  return 0;
}

// The Windows build (RtlGetVersion: GetVersionEx lies to programs without a manifest).
static DWORD windows_build(void) {
  typedef LONG(WINAPI * RtlGetVersionFn)(OSVERSIONINFOW *);
  HMODULE nt = GetModuleHandleW(L"ntdll.dll");
  RtlGetVersionFn get = nt ? (RtlGetVersionFn)(void *)GetProcAddress(nt, "RtlGetVersion") : NULL;
  OSVERSIONINFOW v = {.dwOSVersionInfoSize = sizeof v};
  return get && get(&v) == 0 ? v.dwBuildNumber : 0;
}

// ---- the default recording device: borrowed while a --mic line is open

static const char *state_file;
static const ERole roles[3] = {eConsole, eMultimedia, eCommunications};

static int set_default_role(const wchar_t *id, ERole role) {
  PolicyConfig *pc = NULL;
  if (FAILED(CoCreateInstance(&YV_CLSID_PolicyConfigClient, NULL, CLSCTX_ALL, &YV_IID_IPolicyConfig, (void **)&pc))) return 0;
  int ok = SUCCEEDED(pc->lpVtbl->SetDefaultEndpoint(pc, id, role));
  pc->lpVtbl->Release(pc);
  return ok;
}

// The defaults remembered in the state file (the recording default's id for each role, a line each) go back.
static void give_back(void) {
  if (!state_file) return;
  FILE *f = fopen(state_file, "rb");
  if (!f) return;
  char line[1024];
  for (int r = 0; r < 3 && fgets(line, sizeof line, f); r++) {
    line[strcspn(line, "\r\n")] = 0;
    if (!*line) continue;
    wchar_t *w = wide(line);
    set_default_role(w, roles[r]);
    free(w);
  }
  fclose(f);
  DeleteFileA(state_file);
  logf_("the default recording device was put back");
}

// Remember the defaults (unless remembered already: a line that died keeps the first), then make `mic` the default.
static void borrow(IMMDevice *mic) {
  wchar_t *id = device_id(mic);
  if (!id) return;
  if (state_file && GetFileAttributesA(state_file) == INVALID_FILE_ATTRIBUTES) {
    FILE *f = fopen(state_file, "wb");
    for (int r = 0; f && r < 3; r++) {
      wchar_t *was = default_id(eCapture, roles[r]);
      char *a = utf8(was);
      fprintf(f, "%s\n", a);
      free(a), free(was);
    }
    if (f) fclose(f);
    else logf_("the state file %s cannot be written: a line that dies leaves the cable the default", state_file);
  }
  int ok = 1;
  for (int r = 0; r < 3; r++) ok &= set_default_role(id, roles[r]);
  if (!ok) logf_("the default recording device could not be set");
  free(id);
}

// ---- hearing: process loopback captures (and the room), mixed

#define RING 96000 /* 2 s at 48 kHz */

static int hear_rate = 16000;
#define FRAME (hear_rate / 50)

typedef struct Ear {
  DWORD pid;
  IAudioClient *client;
  IAudioCaptureClient *capture;
  HANDLE event, thread, process;
  int channels, rate, is_float, bits; /* what the capture gives: hear_rate mono when the engine converts */
  short ring[RING];
  LONG64 written, read;
  CRITICAL_SECTION lock;
  double pos; /* the resampler: down by averaging, up by interpolating */
  float acc, prev;
  int accn;
  volatile LONG dead;
  struct Ear *next;
} Ear;

typedef struct {
  IActivateAudioInterfaceCompletionHandlerVtbl *lpVtbl;
  LONG refs;
  HANDLE done;
} Done;

static HRESULT STDMETHODCALLTYPE done_qi(IActivateAudioInterfaceCompletionHandler *self, REFIID riid, void **out) {
  if (IsEqualIID(riid, &IID_IUnknown) || IsEqualIID(riid, &IID_IActivateAudioInterfaceCompletionHandler) || IsEqualIID(riid, &IID_IAgileObject)) {
    *out = self;
    InterlockedIncrement(&((Done *)self)->refs);
    return S_OK;
  }
  *out = NULL;
  return E_NOINTERFACE;
}
static ULONG STDMETHODCALLTYPE done_addref(IActivateAudioInterfaceCompletionHandler *self) { return InterlockedIncrement(&((Done *)self)->refs); }
static ULONG STDMETHODCALLTYPE done_release(IActivateAudioInterfaceCompletionHandler *self) {
  LONG n = InterlockedDecrement(&((Done *)self)->refs);
  if (!n) CloseHandle(((Done *)self)->done), free(self);
  return n;
}
static HRESULT STDMETHODCALLTYPE done_completed(IActivateAudioInterfaceCompletionHandler *self, IActivateAudioInterfaceAsyncOperation *op) {
  (void)op;
  SetEvent(((Done *)self)->done);
  return S_OK;
}
static IActivateAudioInterfaceCompletionHandlerVtbl done_vtbl = {done_qi, done_addref, done_release, done_completed};

// An IAudioClient on the sound of `pid`'s process tree.
static IAudioClient *loopback_client(DWORD pid, HRESULT *why) {
  YV_ACTIVATION_PARAMS params = {YV_ACTIVATION_PROCESS_LOOPBACK, {pid, YV_LOOPBACK_INCLUDE_TREE}};
  PROPVARIANT pv;
  PropVariantInit(&pv);
  pv.vt = VT_BLOB;
  pv.blob.cbSize = sizeof params;
  pv.blob.pBlobData = (BYTE *)&params;
  Done *d = calloc(1, sizeof *d);
  d->lpVtbl = &done_vtbl;
  d->refs = 1;
  d->done = CreateEventW(NULL, FALSE, FALSE, NULL);
  IActivateAudioInterfaceAsyncOperation *op = NULL;
  IAudioClient *client = NULL;
  HRESULT hr = ActivateAudioInterfaceAsync(YV_PROCESS_LOOPBACK_DEVICE, &IID_IAudioClient, &pv, (IActivateAudioInterfaceCompletionHandler *)d, &op);
  if (SUCCEEDED(hr)) {
    if (WaitForSingleObject(d->done, 5000) != WAIT_OBJECT_0) hr = HRESULT_FROM_WIN32(ERROR_TIMEOUT);
    else {
      HRESULT result = E_FAIL;
      IUnknown *unk = NULL;
      hr = IActivateAudioInterfaceAsyncOperation_GetActivateResult(op, &result, &unk);
      if (SUCCEEDED(hr)) hr = result;
      if (SUCCEEDED(hr) && unk) hr = IUnknown_QueryInterface(unk, &IID_IAudioClient, (void **)&client);
      if (unk) IUnknown_Release(unk);
    }
    IActivateAudioInterfaceAsyncOperation_Release(op);
  }
  done_release((IActivateAudioInterfaceCompletionHandler *)d);
  if (why) *why = hr;
  return SUCCEEDED(hr) ? client : NULL;
}

static void ear_push(Ear *e, float v) {
  short s = (short)(fmaxf(-1, fminf(1, v)) * 32767);
  EnterCriticalSection(&e->lock);
  e->ring[e->written % RING] = s;
  e->written++;
  if (e->written - e->read > RING) e->read = e->written - RING;
  LeaveCriticalSection(&e->lock);
}

// One captured sample (mono) into the ring at hear_rate.
static void ear_in(Ear *e, float v) {
  if (e->rate == hear_rate) return ear_push(e, v);
  double step = (double)e->rate / hear_rate;
  if (step > 1) {
    // down: the average of what each output sample spans
    e->acc += v, e->accn++;
    e->pos += 1;
    if (e->pos >= step) {
      e->pos -= step;
      ear_push(e, e->acc / (float)e->accn);
      e->acc = 0, e->accn = 0;
    }
    return;
  }
  // up: output samples fall every `step` input samples, between the previous one (0) and this one (1)
  while (e->pos <= 1.0) {
    ear_push(e, e->prev + (v - e->prev) * (float)e->pos);
    e->pos += step;
  }
  e->pos -= 1.0;
  e->prev = v;
}

static float ear_sample(Ear *e, const BYTE *data, size_t k) {
  if (e->is_float) return ((const float *)data)[k];
  if (e->bits == 16) return ((const short *)data)[k] / 32768.0f;
  return (float)(((const int *)data)[k] / 2147483648.0);
}

static DWORD WINAPI ear_loop(void *arg) {
  Ear *e = arg;
  CoInitializeEx(NULL, COINIT_MULTITHREADED);
  while (running && !e->dead) {
    DWORD w = WaitForSingleObject(e->event, 10); /* an endpoint loopback signals no event: polled */
    if (w != WAIT_OBJECT_0 && w != WAIT_TIMEOUT) break;
    UINT32 packet = 0;
    while (SUCCEEDED(IAudioCaptureClient_GetNextPacketSize(e->capture, &packet)) && packet) {
      BYTE *data = NULL;
      UINT32 frames = 0;
      DWORD flags = 0;
      if (FAILED(IAudioCaptureClient_GetBuffer(e->capture, &data, &frames, &flags, NULL, NULL))) {
        InterlockedExchange(&e->dead, 1);
        break;
      }
      for (UINT32 i = 0; i < frames; i++) {
        float v = 0;
        if (!(flags & AUDCLNT_BUFFERFLAGS_SILENT)) {
          for (int c = 0; c < e->channels; c++) v += ear_sample(e, data, (size_t)i * e->channels + c);
          v /= (float)e->channels;
        }
        ear_in(e, v);
      }
      IAudioCaptureClient_ReleaseBuffer(e->capture, frames);
    }
    if (e->process && WaitForSingleObject(e->process, 0) == WAIT_OBJECT_0) InterlockedExchange(&e->dead, 1);
  }
  CoUninitialize();
  return 0;
}

static Ear *ear_new(void) {
  Ear *e = calloc(1, sizeof *e);
  InitializeCriticalSection(&e->lock);
  return e;
}

static void ear_free(Ear *e) {
  if (e->client) IAudioClient_Release(e->client);
  DeleteCriticalSection(&e->lock);
  free(e);
}

static void ear_run(Ear *e) {
  e->event = CreateEventW(NULL, FALSE, FALSE, NULL);
  IAudioClient_SetEventHandle(e->client, e->event);
  IAudioClient_GetService(e->client, &IID_IAudioCaptureClient, (void **)&e->capture);
  IAudioClient_Start(e->client);
  e->thread = CreateThread(NULL, 0, ear_loop, e, 0, NULL);
}

// Hear `pid`'s process tree; NULL (and `*why`) when it can't be.
static Ear *ear_start(DWORD pid, HRESULT *why) {
  HRESULT hr;
  IAudioClient *client = loopback_client(pid, &hr);
  if (!client) {
    if (why) *why = hr;
    logf_("pid %lu: process loopback cannot be had (0x%08lx)", pid, (unsigned long)hr);
    return NULL;
  }
  Ear *e = ear_new();
  e->pid = pid;
  e->client = client;
  // hear_rate mono, the engine converting; else 48 kHz stereo, brought to it here
  WAVEFORMATEX f = {WAVE_FORMAT_PCM, 1, (DWORD)hear_rate, (DWORD)hear_rate * 2, 2, 16, 0};
  DWORD flags = AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
  hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED, flags, 2000000, 0, &f, NULL);
  if (FAILED(hr)) {
    IAudioClient_Release(client);
    client = e->client = loopback_client(pid, &hr);
    WAVEFORMATEX g = {WAVE_FORMAT_PCM, 2, 48000, 48000 * 4, 4, 16, 0};
    f = g;
    if (client) hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 2000000, 0, &f, NULL);
  }
  if (FAILED(hr)) {
    if (why) *why = hr;
    logf_("pid %lu: the loopback capture cannot start (0x%08lx)", pid, (unsigned long)hr);
    ear_free(e);
    return NULL;
  }
  e->channels = f.nChannels, e->rate = (int)f.nSamplesPerSec, e->bits = 16;
  e->process = OpenProcess(SYNCHRONIZE, FALSE, pid);
  ear_run(e);
  return e;
}

// The room: an endpoint loopback of where calls play (the default communications playing device), never `avoid` (the
// cable's speaker side): then the default playing device, or none when that is the cable too.
static Ear *room_start(const wchar_t *avoid) {
  IMMDevice *d = NULL;
  for (int r = 0; r < 2 && !d; r++) {
    if (FAILED(IMMDeviceEnumerator_GetDefaultAudioEndpoint(devices, eRender, r ? eConsole : eCommunications, &d))) d = NULL;
    if (!d) continue;
    wchar_t *id = device_id(d);
    int own = avoid && id && !wcscmp(id, avoid);
    free(id);
    if (own) {
      IMMDevice_Release(d), d = NULL;
      logf_(r ? "the default playing device is the cable itself: no room" : "the default communications playing device is the cable itself: the room is the default playing device");
    }
  }
  if (!d) return NULL;
  Ear *e = ear_new();
  HRESULT hr = IMMDevice_Activate(d, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&e->client);
  WAVEFORMATEX f = {WAVE_FORMAT_PCM, 1, (DWORD)hear_rate, (DWORD)hear_rate * 2, 2, 16, 0};
  if (SUCCEEDED(hr))
    hr = IAudioClient_Initialize(e->client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, 2000000, 0, &f, NULL);
  if (SUCCEEDED(hr)) e->channels = 1, e->rate = hear_rate, e->bits = 16;
  else if (e->client) {
    // the device's own format, brought down here
    IAudioClient_Release(e->client);
    e->client = NULL;
    WAVEFORMATEX *mix = NULL;
    if (SUCCEEDED(IMMDevice_Activate(d, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&e->client)) && SUCCEEDED(IAudioClient_GetMixFormat(e->client, &mix))) {
      e->channels = mix->nChannels, e->rate = (int)mix->nSamplesPerSec, e->bits = mix->wBitsPerSample;
      e->is_float = mix->wFormatTag == WAVE_FORMAT_IEEE_FLOAT || (mix->wFormatTag == WAVE_FORMAT_EXTENSIBLE && IsEqualGUID(&((WAVEFORMATEXTENSIBLE *)mix)->SubFormat, &KSDATAFORMAT_SUBTYPE_IEEE_FLOAT));
      hr = IAudioClient_Initialize(e->client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK, 2000000, 0, mix, NULL);
      if (SUCCEEDED(hr) && !e->is_float && e->bits != 16 && e->bits != 32) hr = E_FAIL;
      CoTaskMemFree(mix);
    }
  }
  wchar_t *wname = prop_string(d, &PKEY_Device_FriendlyName);
  char *name = utf8(wname);
  IMMDevice_Release(d);
  free(wname);
  if (FAILED(hr) || !e->client) {
    logf_("the room (%s) cannot be heard (0x%08lx)", name, (unsigned long)hr);
    ear_free(e);
    free(name);
    return NULL;
  }
  ear_run(e);
  logf_("the room: %s (%d Hz, %d ch)", name, e->rate, e->channels);
  free(name);
  return e;
}

static void ear_stop(Ear *e) {
  InterlockedExchange(&e->dead, 1);
  if (e->thread) WaitForSingleObject(e->thread, 2000), CloseHandle(e->thread);
  IAudioClient_Stop(e->client);
  if (e->capture) IAudioCaptureClient_Release(e->capture);
  if (e->event) CloseHandle(e->event);
  if (e->process) CloseHandle(e->process);
  ear_free(e);
}

// Up to `n` samples of `e`'s ring added into `mix`. A capture more than 60 ms behind drops the oldest.
static void ear_take(Ear *e, float *mix, int n) {
  EnterCriticalSection(&e->lock);
  LONG64 have = e->written - e->read;
  if (have > (LONG64)n * 4) e->read = e->written - n, have = n;
  int k = have < n ? (int)have : n;
  for (int i = 0; i < k; i++) mix[i] += e->ring[(e->read + i) % RING] / 32768.0f;
  e->read += k;
  LeaveCriticalSection(&e->lock);
}

// ---- the app's processes

typedef struct {
  DWORD pid, ppid;
  wchar_t exe[MAX_PATH];
} Proc;

static Proc *procs_snapshot(int *count) {
  *count = 0;
  HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snap == INVALID_HANDLE_VALUE) return NULL;
  int cap = 512;
  Proc *out = malloc(sizeof(Proc) * cap);
  PROCESSENTRY32W pe = {.dwSize = sizeof pe};
  for (BOOL ok = Process32FirstW(snap, &pe); ok; ok = Process32NextW(snap, &pe)) {
    if (*count == cap) out = realloc(out, sizeof(Proc) * (cap *= 2));
    out[*count].pid = pe.th32ProcessID, out[*count].ppid = pe.th32ParentProcessID;
    wcsncpy(out[*count].exe, pe.szExeFile, MAX_PATH - 1);
    out[*count].exe[MAX_PATH - 1] = 0;
    (*count)++;
  }
  CloseHandle(snap);
  return out;
}

// The file description in the executable's version resource ("微信", "Google Chrome"); "" when none.
static void file_description(DWORD pid, wchar_t *out, size_t cap) {
  out[0] = 0;
  HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!h) return;
  wchar_t path[MAX_PATH];
  DWORD n = MAX_PATH;
  BOOL ok = QueryFullProcessImageNameW(h, 0, path, &n);
  CloseHandle(h);
  if (!ok) return;
  DWORD size = GetFileVersionInfoSizeW(path, NULL);
  if (!size) return;
  void *info = malloc(size);
  if (GetFileVersionInfoW(path, 0, size, info)) {
    struct {
      WORD lang, cp;
    } *tr = NULL;
    UINT len = 0;
    if (VerQueryValueW(info, L"\\VarFileInfo\\Translation", (void **)&tr, &len) && len >= sizeof *tr) {
      wchar_t key[64];
      swprintf(key, 64, L"\\StringFileInfo\\%04x%04x\\FileDescription", tr->lang, tr->cp);
      wchar_t *v = NULL;
      if (VerQueryValueW(info, key, (void **)&v, &len) && v) wcsncpy(out, v, cap - 1), out[cap - 1] = 0;
    }
  }
  free(info);
}

static wchar_t *line_app;
static DWORD line_pid; /* --pid: this process (and its tree) instead of an app's name */
static CRITICAL_SECTION names_lock;

// `p` is the app: its executable's name (with or without ".exe") or its file description, case ignored. A process's
// description is read once (the processes are looked at every 0.5 s, hundreds of them).
static int names_app(const Proc *p) {
  wchar_t base[MAX_PATH];
  wcsncpy(base, p->exe, MAX_PATH - 1);
  base[MAX_PATH - 1] = 0;
  size_t n = wcslen(base);
  if (n > 4 && !_wcsicmp(base + n - 4, L".exe")) base[n - 4] = 0;
  if (!_wcsicmp(base, line_app) || !_wcsicmp(p->exe, line_app)) return 1;
  static struct {
    DWORD pid;
    wchar_t exe[64];
    char match;
  } seen[4096];
  static int nseen;
  EnterCriticalSection(&names_lock);
  for (int i = 0; i < nseen; i++)
    if (seen[i].pid == p->pid && !wcsncmp(seen[i].exe, p->exe, 63)) {
      int m = seen[i].match;
      LeaveCriticalSection(&names_lock);
      return m;
    }
  LeaveCriticalSection(&names_lock);
  wchar_t desc[256];
  file_description(p->pid, desc, 256);
  int m = desc[0] && !_wcsicmp(desc, line_app);
  EnterCriticalSection(&names_lock);
  int k = nseen < 4096 ? nseen++ : (int)(p->pid % 4096);
  seen[k].pid = p->pid, seen[k].match = (char)m;
  wcsncpy(seen[k].exe, p->exe, 63), seen[k].exe[63] = 0;
  LeaveCriticalSection(&names_lock);
  return m;
}

// The app's processes now: `roots` (those it names whose parent is not one of them) and, with `all`, every one of them
// with every descendant. `id` (when given) gets the first root's program name (without ".exe").
static void app_processes(DWORD *roots, int *nroots, int rcap, DWORD *all, int *nall, int acap, wchar_t *id, size_t idcap) {
  *nroots = 0;
  if (nall) *nall = 0;
  int count = 0;
  Proc *ps = procs_snapshot(&count);
  if (!ps) return;
  char *in = calloc(count ? count : 1, 1);
  DWORD self = GetCurrentProcessId();
  for (int i = 0; i < count; i++)
    if (ps[i].pid && ps[i].pid != self && (line_pid ? ps[i].pid == line_pid : names_app(&ps[i]))) in[i] = 1;
  for (int i = 0; i < count && *nroots < rcap; i++) {
    if (!in[i]) continue;
    int parent_in = 0;
    for (int k = 0; k < count; k++)
      if (in[k] && k != i && ps[k].pid == ps[i].ppid) parent_in = 1;
    if (parent_in) continue;
    if (id && !*nroots) {
      wcsncpy(id, ps[i].exe, idcap - 1), id[idcap - 1] = 0;
      size_t n = wcslen(id);
      if (n > 4 && !_wcsicmp(id + n - 4, L".exe")) id[n - 4] = 0;
    }
    roots[(*nroots)++] = ps[i].pid;
  }
  if (all) {
    for (int grew = 1; grew;) {
      grew = 0;
      for (int i = 0; i < count; i++) {
        if (in[i] || !ps[i].ppid || ps[i].pid == self) continue;
        for (int k = 0; k < count; k++)
          if (in[k] && ps[k].pid == ps[i].ppid) {
            in[i] = 1, grew = 1;
            break;
          }
      }
    }
    for (int i = 0; i < count && *nall < acap; i++)
      if (in[i]) all[(*nall)++] = ps[i].pid;
  }
  free(in), free(ps);
}

// ---- speaking: the voice into the cable

typedef struct {
  LONG64 at;
  double id;
} Mark;

typedef struct {
  IAudioClient *client;
  IAudioRenderClient *render;
  HANDLE event, thread;
  UINT32 frames;
  int channels, rate, is_float, bits;
  CRITICAL_SECTION lock;
  float *queue;
  size_t qcap, qhead, qlen;
  LONG64 enqueued, consumed;
  Mark marks[256];
  int nmarks;
  double source_rate, position;
  float last;
} Voice;

static Voice voice;

static void voice_fill(UINT32 n) {
  BYTE *buf = NULL;
  if (FAILED(IAudioRenderClient_GetBuffer(voice.render, n, &buf))) return;
  EnterCriticalSection(&voice.lock);
  for (UINT32 i = 0; i < n; i++) {
    float v = 0;
    if (voice.qlen) {
      v = voice.queue[voice.qhead];
      voice.qhead = (voice.qhead + 1) % voice.qcap, voice.qlen--;
      voice.consumed++;
    }
    for (int c = 0; c < voice.channels; c++) {
      size_t k = (size_t)i * voice.channels + c;
      if (voice.is_float) ((float *)buf)[k] = v;
      else if (voice.bits == 16) ((short *)buf)[k] = (short)(v * 32767);
      else ((int *)buf)[k] = (int)(v * 2147483647.0);
    }
  }
  LeaveCriticalSection(&voice.lock);
  IAudioRenderClient_ReleaseBuffer(voice.render, n, 0);
}

static DWORD WINAPI voice_loop(void *arg) {
  (void)arg;
  CoInitializeEx(NULL, COINIT_MULTITHREADED);
  while (running) {
    if (WaitForSingleObject(voice.event, 200) != WAIT_OBJECT_0) continue;
    UINT32 pad = 0;
    if (FAILED(IAudioClient_GetCurrentPadding(voice.client, &pad))) break;
    if (voice.frames > pad) voice_fill(voice.frames - pad);
  }
  CoUninitialize();
  return 0;
}

static int voice_start(IMMDevice *speaker) {
  voice.source_rate = 16000; /* until a rate comes */
  if (FAILED(IMMDevice_Activate(speaker, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&voice.client))) return 0;
  // a communications stream: not ducked by a call starting
  IAudioClient2 *c2 = NULL;
  if (SUCCEEDED(IAudioClient_QueryInterface(voice.client, &IID_IAudioClient2, (void **)&c2))) {
    AudioClientProperties props = {sizeof props, FALSE, AudioCategory_Communications, 0};
    IAudioClient2_SetClientProperties(c2, &props);
    IAudioClient2_Release(c2);
  }
  WAVEFORMATEX *mix = NULL;
  if (FAILED(IAudioClient_GetMixFormat(voice.client, &mix))) return 0;
  voice.channels = mix->nChannels, voice.rate = (int)mix->nSamplesPerSec, voice.bits = mix->wBitsPerSample;
  voice.is_float = mix->wFormatTag == WAVE_FORMAT_IEEE_FLOAT || (mix->wFormatTag == WAVE_FORMAT_EXTENSIBLE && IsEqualGUID(&((WAVEFORMATEXTENSIBLE *)mix)->SubFormat, &KSDATAFORMAT_SUBTYPE_IEEE_FLOAT));
  HRESULT hr = IAudioClient_Initialize(voice.client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 400000, 0, mix, NULL);
  CoTaskMemFree(mix);
  if (FAILED(hr)) return logf_("the cable cannot be played into (0x%08lx)", (unsigned long)hr), 0;
  IAudioClient_GetBufferSize(voice.client, &voice.frames);
  IAudioClient_GetService(voice.client, &IID_IAudioRenderClient, (void **)&voice.render);
  IAudioSessionControl *sc = NULL;
  if (SUCCEEDED(IAudioClient_GetService(voice.client, &IID_IAudioSessionControl, (void **)&sc))) {
    IAudioSessionControl2 *sc2 = NULL;
    if (SUCCEEDED(IAudioSessionControl_QueryInterface(sc, &IID_IAudioSessionControl2, (void **)&sc2))) {
      IAudioSessionControl2_SetDuckingPreference(sc2, TRUE);  // TRUE: opt out of ducking
      IAudioSessionControl2_Release(sc2);
    }
    IAudioSessionControl_Release(sc);
  }
  voice.qcap = (size_t)voice.rate * 120; /* two minutes queued at most */
  voice.queue = malloc(sizeof(float) * voice.qcap);
  voice.event = CreateEventW(NULL, FALSE, FALSE, NULL);
  IAudioClient_SetEventHandle(voice.client, voice.event);
  voice_fill(voice.frames);
  IAudioClient_Start(voice.client);
  voice.thread = CreateThread(NULL, 0, voice_loop, NULL, 0, NULL);
  SetThreadPriority(voice.thread, THREAD_PRIORITY_TIME_CRITICAL);
  return 1;
}

static void voice_stop(void) {
  if (!voice.client) return;
  if (voice.thread) WaitForSingleObject(voice.thread, 2000), CloseHandle(voice.thread);
  IAudioClient_Stop(voice.client);
  if (voice.render) IAudioRenderClient_Release(voice.render);
  IAudioClient_Release(voice.client);
  voice.client = NULL;
}

static void voice_rate(double r) {
  if (r < 8000 || r > 48000) return;
  EnterCriticalSection(&voice.lock);
  voice.source_rate = r, voice.position = 0, voice.last = 0;
  LeaveCriticalSection(&voice.lock);
}

// s16le mono at the rate last named, resampled (linear) to the device's rate and queued.
static void voice_enqueue(const unsigned char *pcm, size_t bytes) {
  size_t n = bytes / 2;
  if (!n || !voice.client) return;
  EnterCriticalSection(&voice.lock);
  double step = voice.source_rate / voice.rate, p = voice.position;
#define S16(k) ((short)(pcm[(k) * 2] | pcm[(k) * 2 + 1] << 8) / 32768.0f)
  // output samples at p (in input samples; -1 … 0 is between the last chunk's last sample and this one's first)
  while (p < (double)(n - 1)) {
    long i = (long)floor(p);
    float a = i < 0 ? voice.last : S16(i), b = S16(i + 1);
    float v = a + (b - a) * (float)(p - (double)i);
    if (voice.qlen < voice.qcap) {
      voice.queue[(voice.qhead + voice.qlen) % voice.qcap] = v;
      voice.qlen++;
      voice.enqueued++;
    }
    p += step;
  }
  voice.position = p - (double)n;
  voice.last = S16(n - 1);
#undef S16
  LeaveCriticalSection(&voice.lock);
}

static void voice_mark(double id) {
  EnterCriticalSection(&voice.lock);
  if (voice.nmarks < 256) voice.marks[voice.nmarks].at = voice.enqueued, voice.marks[voice.nmarks].id = id, voice.nmarks++;
  else logf_("more than 256 marks waiting: mark %.0f dropped", id);
  LeaveCriticalSection(&voice.lock);
}

// What is queued goes; the marks waiting are answered at once (what is before them will never play).
static void voice_clear(void) {
  double ids[256];
  EnterCriticalSection(&voice.lock);
  int k = voice.nmarks;
  for (int i = 0; i < k; i++) ids[i] = voice.marks[i].id;
  voice.qhead = voice.qlen = 0;
  voice.consumed = voice.enqueued;
  voice.nmarks = 0, voice.position = 0, voice.last = 0;
  LeaveCriticalSection(&voice.lock);
  for (int i = 0; i < k; i++) {
    buf_t b = {0};
    buf_fmt(&b, "{\"t\":\"marked\",\"id\":%.17g}", ids[i]);
    send_json(&b);
  }
}

// The marks everything before which was played, answered.
static void voice_answer_marks(void) {
  double ids[256];
  int k = 0;
  EnterCriticalSection(&voice.lock);
  while (k < voice.nmarks && voice.marks[k].at <= voice.consumed) ids[k] = voice.marks[k].id, k++;
  if (k) memmove(voice.marks, voice.marks + k, sizeof voice.marks[0] * (voice.nmarks - k)), voice.nmarks -= k;
  LeaveCriticalSection(&voice.lock);
  for (int i = 0; i < k; i++) {
    buf_t b = {0};
    buf_fmt(&b, "{\"t\":\"marked\",\"id\":%.17g}", ids[i]);
    send_json(&b);
  }
}

// ---- whether the app records a microphone

static wchar_t *cable_mic_id;

// The recording endpoint one of `pids` records from now (an active capture session): its name (malloc'd UTF-8) and
// whether it is the cable's; NULL: none.
static char *recording_device(const DWORD *pids, int n, int *ours) {
  char *found = NULL;
  *ours = 0;
  IMMDeviceCollection *c = NULL;
  UINT count = 0;
  if (FAILED(IMMDeviceEnumerator_EnumAudioEndpoints(devices, eCapture, DEVICE_STATE_ACTIVE, &c))) return NULL;
  IMMDeviceCollection_GetCount(c, &count);
  for (UINT i = 0; i < count && !found; i++) {
    IMMDevice *d = NULL;
    if (FAILED(IMMDeviceCollection_Item(c, i, &d))) continue;
    IAudioSessionManager2 *m = NULL;
    IAudioSessionEnumerator *e = NULL;
    if (SUCCEEDED(IMMDevice_Activate(d, &IID_IAudioSessionManager2, CLSCTX_ALL, NULL, (void **)&m)) && SUCCEEDED(IAudioSessionManager2_GetSessionEnumerator(m, &e))) {
      int sessions = 0;
      IAudioSessionEnumerator_GetCount(e, &sessions);
      for (int k = 0; k < sessions && !found; k++) {
        IAudioSessionControl *sc = NULL;
        IAudioSessionControl2 *sc2 = NULL;
        if (FAILED(IAudioSessionEnumerator_GetSession(e, k, &sc))) continue;
        AudioSessionState state = AudioSessionStateInactive;
        DWORD pid = 0;
        IAudioSessionControl_GetState(sc, &state);
        if (state == AudioSessionStateActive && SUCCEEDED(IAudioSessionControl_QueryInterface(sc, &IID_IAudioSessionControl2, (void **)&sc2))) {
          IAudioSessionControl2_GetProcessId(sc2, &pid);
          for (int p = 0; p < n; p++)
            if (pids[p] == pid) {
              wchar_t *name = prop_string(d, &PKEY_Device_FriendlyName), *id = device_id(d);
              found = utf8(name);
              *ours = cable_mic_id && id && !wcscmp(id, cable_mic_id);
              free(name), free(id);
              break;
            }
          IAudioSessionControl2_Release(sc2);
        }
        IAudioSessionControl_Release(sc);
      }
    }
    if (e) IAudioSessionEnumerator_Release(e);
    if (m) IAudioSessionManager2_Release(m);
    IMMDevice_Release(d);
  }
  IMMDeviceCollection_Release(c);
  return found;
}

static int said_on = -1, said_ours = 0, said_gone = 0; /* -1: not said yet */
static char said_device[512];

// {"t":"recording"} when whether (or from where) the app records changed; {"t":"gone"} when its processes went.
static void watch_app(void) {
  DWORD roots[64], pids[1024];
  int nroots = 0, n = 0, ours = 0;
  app_processes(roots, &nroots, 64, pids, &n, 1024, NULL, 0);
  char *dev = n ? recording_device(pids, n, &ours) : NULL;
  int on = dev != NULL;
  if (on != said_on || (on && (strcmp(dev, said_device) || ours != said_ours))) {
    said_on = on, said_ours = ours;
    snprintf(said_device, sizeof said_device, "%s", dev ? dev : "");
    buf_t b = {0};
    buf_fmt(&b, "{\"t\":\"recording\",\"on\":%s,\"device\":", on ? "true" : "false");
    if (on) buf_json(&b, said_device);
    else buf_str(&b, "null");
    buf_fmt(&b, ",\"ours\":%s}", ours ? "true" : "false");
    send_json(&b);
    if (on) logf_("the app records %s%s", said_device, ours ? " (the line's microphone)" : "");
    else logf_("the app records no microphone");
  }
  free(dev);
  if (!n && !said_gone) {
    said_gone = 1;
    buf_t b = {0};
    buf_str(&b, "{\"t\":\"gone\"}");
    send_json(&b);
    logf_("the app has no process any more");
  } else if (n) said_gone = 0;
}

// ---- the line

#define MAX_EARS 32
static Ear *ears, *room;
static CRITICAL_SECTION ears_lock;
static int hearing; /* --app */

static int ears_count(void) {
  int n = 0;
  for (Ear *e = ears; e; e = e->next) n++;
  return n;
}

// The app's processes looked at again: a new root is heard, a gone one dropped.
static void retarget(void) {
  DWORD roots[MAX_EARS];
  int n = 0;
  app_processes(roots, &n, MAX_EARS, NULL, NULL, 0, NULL, 0);
  EnterCriticalSection(&ears_lock);
  for (Ear **pp = &ears; *pp;) {
    Ear *e = *pp;
    if (e->dead) {
      *pp = e->next;
      logf_("pid %lu left", e->pid);
      ear_stop(e);
      continue;
    }
    pp = &e->next;
  }
  for (int i = 0; i < n; i++) {
    int have = 0;
    for (Ear *e = ears; e; e = e->next)
      if (e->pid == roots[i]) have = 1;
    if (have || ears_count() >= MAX_EARS) continue;
    Ear *e = ear_start(roots[i], NULL);
    if (e) e->next = ears, ears = e, logf_("now hearing pid %lu", roots[i]);
  }
  LeaveCriticalSection(&ears_lock);
}

// Every 20 ms on the wall clock: the app's sound up (the room's while its own streams have been silent 1.5 s), and the
// marks whose voice has played.
static DWORD WINAPI pump_loop(void *arg) {
  (void)arg;
  CoInitializeEx(NULL, COINIT_MULTITHREADED);
  LARGE_INTEGER freq, t0, now;
  QueryPerformanceFrequency(&freq);
  QueryPerformanceCounter(&t0);
  LONG64 tick = 0, own_at = -1000;
  int in_room = 0;
  float *mix = malloc(sizeof(float) * FRAME), *from_room = malloc(sizeof(float) * FRAME);
  short *out = malloc(sizeof(short) * FRAME);
  while (running) {
    tick++;
    for (;;) {
      QueryPerformanceCounter(&now);
      double due = (double)tick * 0.02, at = (double)(now.QuadPart - t0.QuadPart) / (double)freq.QuadPart;
      if (at >= due) {
        if (at - due > 0.5) tick = (LONG64)(at / 0.02); /* asleep for a while: no burst to catch up */
        break;
      }
      DWORD ms = (DWORD)((due - at) * 1000);
      Sleep(ms ? ms : 1);
    }
    if (hearing) {
      if (tick % 50 == 0) retarget();
      memset(mix, 0, sizeof(float) * FRAME);
      memset(from_room, 0, sizeof(float) * FRAME);
      float own = 0;
      EnterCriticalSection(&ears_lock);
      for (Ear *e = ears; e; e = e->next) ear_take(e, mix, FRAME);
      if (room) ear_take(room, from_room, FRAME);
      LeaveCriticalSection(&ears_lock);
      for (int i = 0; i < FRAME; i++) own = fmaxf(own, fabsf(mix[i]));
      if (own > 0.0005f) own_at = tick;
      int use_room = room && tick - own_at > 75;
      if (use_room != in_room) logf_(use_room ? "the app's own streams are silent: hearing the room" : "hearing the app's own streams"), in_room = use_room;
      const float *src = use_room ? from_room : mix;
      for (int i = 0; i < FRAME; i++) out[i] = (short)(fmaxf(-1, fminf(1, src[i])) * 32767);
      record(2, out, sizeof(short) * FRAME, NULL, 0);
    }
    if (voice.client) voice_answer_marks();
  }
  free(mix), free(from_room), free(out);
  CoUninitialize();
  return 0;
}

// Every 0.5 s, off the sound's thread (it reads every process): whether the app records a microphone.
static DWORD WINAPI app_loop(void *arg) {
  (void)arg;
  CoInitializeEx(NULL, COINIT_MULTITHREADED);
  while (running) {
    watch_app();
    for (int i = 0; i < 10 && running; i++) Sleep(50);
  }
  CoUninitialize();
  return 0;
}

// Opens the line: `ready` sent (1), or an `error` (0).
static int open_line(int want_mic) {
  DWORD roots[MAX_EARS];
  int n = 0;
  wchar_t id[MAX_PATH] = {0};
  if (hearing) {
    app_processes(roots, &n, MAX_EARS, NULL, NULL, 0, id, MAX_PATH);
    if (!n) {
      char msg[600];
      if (line_pid) snprintf(msg, sizeof msg, "no process %lu", line_pid);
      else {
        char *a = utf8(line_app);
        snprintf(msg, sizeof msg, "no running app is called %s", a);
        free(a);
      }
      return send_error(404, msg), 0;
    }
    DWORD build = windows_build();
    if (build && build < PROCESS_LOOPBACK_BUILD) {
      char msg[200];
      snprintf(msg, sizeof msg, "hearing one app needs Windows build %d or later (this is %lu)", PROCESS_LOOPBACK_BUILD, build);
      return send_error(503, msg), 0;
    }
  }
  IMMDevice *mic = NULL, *speaker = NULL;
  char *mic_name = NULL, *mic_uid = NULL;
  wchar_t *speaker_id = NULL;
  if (want_mic) {
    if (!find_cable(&mic, &speaker))
      return send_error(503, "no virtual microphone to speak into: install VB-CABLE (vb-audio.com), or name one with YOYO_VOICE_MIC / YOYO_VOICE_SPEAKER"), 0;
    wchar_t *w = prop_string(mic, &PKEY_Device_FriendlyName);
    mic_name = utf8(w);
    free(w);
    cable_mic_id = device_id(mic);
    mic_uid = utf8(cable_mic_id);
    speaker_id = device_id(speaker);
    if (!voice_start(speaker)) {
      char msg[600];
      snprintf(msg, sizeof msg, "the virtual cable %s cannot be played into", mic_name);
      IMMDevice_Release(mic), IMMDevice_Release(speaker);
      return send_error(503, msg), 0;
    }
  }
  if (hearing) {
    HRESULT why = S_OK;
    for (int i = 0; i < n; i++) {
      Ear *e = ear_start(roots[i], &why);
      if (e) e->next = ears, ears = e;
    }
    if (!ears) {
      char msg[200];
      snprintf(msg, sizeof msg, "the app's sound cannot be heard: process loopback failed (0x%08lx)", (unsigned long)why);
      voice_stop();
      if (mic) IMMDevice_Release(mic), IMMDevice_Release(speaker);
      return send_error(503, msg), 0;
    }
    if (!speaker_id) {
      // no microphone taken, but a cable there (another line may speak into it): its speaker side is still not the room
      IMMDevice *m = NULL, *sp = NULL;
      if (find_cable(&m, &sp)) speaker_id = device_id(sp), IMMDevice_Release(m), IMMDevice_Release(sp);
    }
    if (!getenv("YOYO_VOICE_NO_ROOM")) room = room_start(speaker_id);
  }
  if (want_mic) borrow(mic), IMMDevice_Release(mic), IMMDevice_Release(speaker);
  free(speaker_id);
  buf_t b = {0};
  buf_str(&b, "{\"t\":\"ready\",\"app\":");
  if (hearing) {
    char *a = utf8(id);
    buf_str(&b, "{\"id\":");
    buf_json(&b, a);
    buf_str(&b, ",\"pids\":[");
    for (int i = 0; i < n; i++) buf_fmt(&b, "%s%lu", i ? "," : "", roots[i]);
    buf_str(&b, "]}");
    free(a);
  } else buf_str(&b, "null");
  buf_str(&b, ",\"mic\":");
  if (want_mic) {
    buf_str(&b, "{\"device\":");
    buf_json(&b, mic_name);
    buf_str(&b, ",\"uid\":");
    buf_json(&b, mic_uid);
    buf_str(&b, ",\"fed\":true}");
  } else buf_str(&b, "null");
  buf_str(&b, "}");
  send_json(&b);
  logf_("open: %s%s%s", hearing ? "hearing the app" : "", hearing && want_mic ? ", " : "", want_mic ? "speaking into the cable" : "");
  free(mic_name), free(mic_uid);
  return 1;
}

static int serve(int want_mic) {
  if (!open_line(want_mic)) return 1;
  HANDLE pump = CreateThread(NULL, 0, pump_loop, NULL, 0, NULL);
  SetThreadPriority(pump, THREAD_PRIORITY_HIGHEST);
  HANDLE app = hearing ? CreateThread(NULL, 0, app_loop, NULL, 0, NULL) : NULL;
  unsigned char *payload = NULL;
  size_t cap = 0;
  for (;;) {
    uint8_t head[5];
    if (!in_exact(head, 5)) break;
    uint32_t len = (uint32_t)head[1] << 24 | (uint32_t)head[2] << 16 | (uint32_t)head[3] << 8 | head[4];
    if (len > (4u << 20) + 64) {
      logf_("a frame of %u bytes: the line ends", len);
      break;
    }
    if (len + 1 > cap) payload = realloc(payload, cap = len + 1);
    if (len && !in_exact(payload, len)) break;
    payload[len] = 0;
    if (head[0] == 2) voice_enqueue(payload, len);
    else if (head[0] == 1) {
      const char *j = (const char *)payload;
      if (json_is(j, "t", "rate")) voice_rate(json_number(j, "hz", 0));
      else if (json_is(j, "t", "mark") && voice.client) voice_mark(json_number(j, "id", 0));
      else if (json_is(j, "t", "clear")) voice_clear();
    }
  }
  free(payload);
  InterlockedExchange(&running, 0);
  WaitForSingleObject(pump, 2000), CloseHandle(pump);
  if (app) WaitForSingleObject(app, 3000), CloseHandle(app);
  while (ears) {
    Ear *e = ears;
    ears = e->next;
    ear_stop(e);
  }
  if (room) ear_stop(room), room = NULL;
  voice_stop();
  if (want_mic) give_back();
  logf_("closed");
  return 0;
}

// --probe: what this computer can do, one JSON line — {"loopback":…,"cable":…} (/status.features voiceLine / voiceMic)
static int probe(void) {
  IMMDevice *mic, *speaker;
  int cable = find_cable(&mic, &speaker);
  if (cable) IMMDevice_Release(mic), IMMDevice_Release(speaker);
  printf("{\"loopback\":%s,\"cable\":%s}\n", windows_build() >= PROCESS_LOOPBACK_BUILD ? "true" : "false", cable ? "true" : "false");
  fflush(stdout);
  return 0;
}

// ---- by hand

static void list_endpoints(void) {
  const char *flows[] = {"playing", "recording"};
  for (int f = 0; f < 2; f++) {
    EDataFlow flow = f ? eCapture : eRender;
    wchar_t *dc = default_id(flow, eConsole), *dm = default_id(flow, eCommunications);
    IMMDeviceCollection *c = NULL;
    UINT n = 0;
    if (FAILED(IMMDeviceEnumerator_EnumAudioEndpoints(devices, flow, DEVICE_STATE_ACTIVE, &c))) continue;
    IMMDeviceCollection_GetCount(c, &n);
    for (UINT i = 0; i < n; i++) {
      IMMDevice *d = NULL;
      if (FAILED(IMMDeviceCollection_Item(c, i, &d))) continue;
      wchar_t *id = device_id(d), *name = prop_string(d, &PKEY_Device_FriendlyName);
      char *a = utf8(name);
      printf("%s %s%s%s\n", flows[f], a, dc && id && !wcscmp(dc, id) ? " [default]" : "", dm && id && !wcscmp(dm, id) ? " [communications]" : "");
      free(a), free(id), free(name);
      IMMDevice_Release(d);
    }
    IMMDeviceCollection_Release(c);
    free(dc), free(dm);
  }
  IMMDevice *mic, *speaker;
  if (find_cable(&mic, &speaker)) {
    wchar_t *m = prop_string(mic, &PKEY_Device_FriendlyName), *s = prop_string(speaker, &PKEY_Device_FriendlyName);
    char *a = utf8(m), *b = utf8(s);
    printf("cable: speak into \"%s\", the app records \"%s\"\n", b, a);
    free(a), free(b), free(m), free(s);
    IMMDevice_Release(mic), IMMDevice_Release(speaker);
  } else printf("cable: none\n");
  DWORD build = windows_build();
  printf("process loopback: %s (build %lu)\n", build >= PROCESS_LOOPBACK_BUILD ? "yes" : "no", build);
  printf("state file: %s\n", state_file && GetFileAttributesA(state_file) != INVALID_FILE_ATTRIBUTES ? "present (a line did not put the default back: --restore)" : "none");
}

static int record_by_hand(int seconds) {
  IMMDevice *mic, *speaker;
  if (!find_cable(&mic, &speaker)) return printf("cable: none\n"), 1;
  IAudioClient *c = NULL;
  IMMDevice_Activate(mic, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&c);
  WAVEFORMATEX f = {WAVE_FORMAT_PCM, 1, 16000, 32000, 2, 16, 0};
  HRESULT hr = c ? IAudioClient_Initialize(c, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, 2000000, 0, &f, NULL) : E_FAIL;
  if (FAILED(hr)) return printf("record: 0x%08lx\n", (unsigned long)hr), 1;
  IAudioCaptureClient *cap = NULL;
  IAudioClient_GetService(c, &IID_IAudioCaptureClient, (void **)&cap);
  IAudioClient_Start(c);
  for (int s = 0; s < seconds * 2; s++) {
    Sleep(500);
    float peak = 0;
    UINT32 packet = 0;
    while (SUCCEEDED(IAudioCaptureClient_GetNextPacketSize(cap, &packet)) && packet) {
      BYTE *data;
      UINT32 frames;
      DWORD flags;
      IAudioCaptureClient_GetBuffer(cap, &data, &frames, &flags, NULL, NULL);
      if (!(flags & AUDCLNT_BUFFERFLAGS_SILENT))
        for (UINT32 i = 0; i < frames; i++) peak = fmaxf(peak, fabsf(((short *)data)[i] / 32768.0f));
      IAudioCaptureClient_ReleaseBuffer(cap, frames);
    }
    printf("cable microphone peak %.4f\n", peak), fflush(stdout);
  }
  IAudioClient_Stop(c);
  return 0;
}

static int tone_by_hand(int seconds) {
  IMMDevice *mic = NULL, *speaker = NULL;
  if (!find_cable(&mic, &speaker)) return printf("cable: none\n"), 1;
  if (!voice_start(speaker)) return 1;
  voice_rate(16000);
  short buf[16000];
  for (int i = 0; i < 16000; i++) buf[i] = (short)(0.25 * 32767 * sin(2 * 3.14159265 * 440 * i / 16000.0));
  for (int s = 0; s < seconds; s++) voice_enqueue((unsigned char *)buf, sizeof buf);
  double t0 = now_ms();
  voice_mark(1);
  printf("tone: %d s into the cable\n", seconds), fflush(stdout);
  for (int i = 0; i < seconds * 20 + 40; i++) {
    Sleep(50);
    EnterCriticalSection(&voice.lock);
    int left = voice.nmarks && voice.marks[0].at > voice.consumed;
    LeaveCriticalSection(&voice.lock);
    if (!left) break;
  }
  printf("tone: played (the mark after %.2f s)\n", (now_ms() - t0) / 1000);
  InterlockedExchange(&running, 0);
  voice_stop();
  return 0;
}

int main(int argc, char **argv) {
  const char *mode = NULL, *app = NULL;
  int want_mic = 0, seconds = 5;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--app") && i + 1 < argc) app = argv[++i];
    else if (!strcmp(argv[i], "--pid") && i + 1 < argc) line_pid = (DWORD)strtoul(argv[++i], NULL, 10);
    else if (!strcmp(argv[i], "--mic")) want_mic = 1;
    else if (!strcmp(argv[i], "--hear") && i + 1 < argc) hear_rate = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--state") && i + 1 < argc) state_file = argv[++i];
    else if (!strcmp(argv[i], "--seconds") && i + 1 < argc) seconds = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--list") || !strcmp(argv[i], "--restore") || !strcmp(argv[i], "--record") || !strcmp(argv[i], "--tone") || !strcmp(argv[i], "--probe")) mode = argv[i] + 2;
    else {
      fprintf(stderr, "usage: yoyo-winvoice [--app <name> | --pid <n>] [--mic] [--hear <hz>] [--state <file>] | --list | --restore | --tone | --record [--seconds n]\n");
      return 2;
    }
  }
  if (hear_rate < 8000 || hear_rate > 48000 || hear_rate % 50) hear_rate = 16000;
  if (seconds < 1 || seconds > 600) seconds = 5;
  helper_init();
  InitializeCriticalSection(&ears_lock);
  InitializeCriticalSection(&names_lock);
  InitializeCriticalSection(&voice.lock);
  timeBeginPeriod(1);
  CoInitializeEx(NULL, COINIT_MULTITHREADED);
  if (FAILED(CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &IID_IMMDeviceEnumerator, (void **)&devices))) {
    if (!mode) send_error(503, "no audio devices (MMDeviceEnumerator)");
    else logf_("no audio devices (MMDeviceEnumerator)");
    return 1;
  }
  if (!mode) {
    if (!app && !line_pid && !want_mic) return send_error(400, "nothing to do: --app, --pid or --mic"), 1;
    // a --mic line that died put nothing back: done now (the server runs one --mic line at a time)
    if (want_mic) give_back();
    if (line_pid) hearing = 1;
    else if (app) line_app = wide(app), hearing = 1;
    return serve(want_mic);
  }
  if (!strcmp(mode, "restore")) return give_back(), 0;
  if (!strcmp(mode, "list")) return list_endpoints(), 0;
  if (!strcmp(mode, "probe")) return probe();
  if (!strcmp(mode, "record")) return record_by_hand(seconds);
  return tone_by_hand(seconds);
}
