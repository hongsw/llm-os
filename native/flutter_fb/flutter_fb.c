// flutter_fb: a Flutter embedder that draws straight onto /dev/fb0.
//
// No window system, no GPU, no GTK: the engine renders with its software
// (Skia raster) backend into a buffer, and the present callback copies that
// buffer into the mmap'ed framebuffer. Keyboard input comes from evdev
// (/dev/input/event*), is turned into characters here (US layout), and is
// sent to the Dart side on the platform channel "llmos/key" as a UTF-8 string:
//
//   "c:<text>"   a typed character (already shifted)
//   "k:<name>"   Enter, Backspace, Delete, Left, Right, Up, Down, Home, End,
//                Escape, Tab, PageUp, PageDown, HanEng (Hangul/Latin toggle:
//                the Hangul key, Right Alt or Shift+Space)
//
// Lines on stdin are injected the same way ("c:..." / "k:..."), so a parent
// process (BEAM, a test) can type without a keyboard. "a:<key> disk|memory"
// (or "a:") is passed on the same way: the machine's API key for the home
// screen (docs/first-boot-key.ko.md). It is never printed here: what this
// program prints ends up in the serial log. The line "q:" makes the
// embedder shut the engine down and exit 0 (LlmOs.Display uses it to switch
// between the home screen and an app's screen, docs/apps/README.md).
//
// Without a framebuffer (--headless, or /dev/fb0 missing) frames go to a PPM
// file (--snapshot), which is how the app is checked on a build host.
//
// The text console shares the framebuffer. Like an X server, flutter_fb puts
// the active virtual terminal into graphics mode (KDSETMODE KD_GRAPHICS) so
// the kernel stops drawing text over the app, and turns the VT's own keyboard
// handling off (KDSKBMODE K_OFF) so typing is not also echoed by the tty. Both
// are restored on exit. This happens at the first frame, so the boot log and
// logo stay on screen until the app can replace them. --keep-console skips it.
//
// Usage: flutter_fb --assets DIR --icu FILE [--aot APP.so] [--fb /dev/fb0] [--snapshot F.ppm]
//                   [--size WxH] [--ratio R] [--headless] [--exit-after-ms N]
//                   [--keep-console] [--stats] [-- engine switches...]
//
// --aot loads the app compiled ahead of time (gen_snapshot ELF); it needs a
// release or profile libflutter_engine.so. Without it the engine must be a
// debug (JIT) build that runs kernel_blob.bin from the assets.
//
// Threads: every engine call that is not explicitly thread-safe happens on the
// main thread, which is also the platform task runner (a small timed queue).

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/input.h>
#include <linux/kd.h>
#include <signal.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "flutter_embedder.h"

#define MAX_INPUTS 8
#define MAX_TASKS 1024

static void logf_(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  fputs("[flutter_fb] ", stderr);
  vfprintf(stderr, fmt, ap);
  fputc('\n', stderr);
  va_end(ap);
}

// ------------------------------------------------------------------ display

static struct {
  int fd;
  uint8_t *mem;
  size_t mem_len;
  uint32_t width, height, stride, bpp;
  bool bgr;  // framebuffer stores red in the low byte (rare)
  // headless
  const char *snapshot;
  uint8_t *shadow;  // last frame, width*height*4, B,G,R,A
} fb = {.fd = -1};

static bool fb_open(const char *path) {
  int fd = open(path, O_RDWR | O_CLOEXEC);
  if (fd < 0) {
    logf_("open %s: %s", path, strerror(errno));
    return false;
  }
  struct fb_var_screeninfo var;
  struct fb_fix_screeninfo fix;
  if (ioctl(fd, FBIOGET_VSCREENINFO, &var) < 0 || ioctl(fd, FBIOGET_FSCREENINFO, &fix) < 0) {
    logf_("fb ioctl: %s", strerror(errno));
    close(fd);
    return false;
  }
  if (var.bits_per_pixel != 32) {
    logf_("fb has %u bpp; only 32 bpp is supported", var.bits_per_pixel);
    close(fd);
    return false;
  }
  size_t len = (size_t)fix.line_length * var.yres;
  void *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (mem == MAP_FAILED) {
    logf_("fb mmap: %s", strerror(errno));
    close(fd);
    return false;
  }
  fb.fd = fd;
  fb.mem = mem;
  fb.mem_len = len;
  fb.width = var.xres;
  fb.height = var.yres;
  fb.stride = fix.line_length;
  fb.bpp = var.bits_per_pixel;
  fb.bgr = var.red.offset == 0;
  logf_("fb %s %ux%u stride %u red@%u", path, fb.width, fb.height, fb.stride, var.red.offset);
  return true;
}

static void write_ppm(void) {
  if (!fb.snapshot || !fb.shadow) return;
  char tmp[4096];
  snprintf(tmp, sizeof tmp, "%s.tmp", fb.snapshot);
  FILE *f = fopen(tmp, "wb");
  if (!f) return;
  fprintf(f, "P6\n%u %u\n255\n", fb.width, fb.height);
  uint8_t *row = malloc(fb.width * 3);
  for (uint32_t y = 0; y < fb.height; y++) {
    const uint8_t *s = fb.shadow + (size_t)y * fb.width * 4;
    for (uint32_t x = 0; x < fb.width; x++) {
      row[x * 3 + 0] = s[x * 4 + 2];
      row[x * 3 + 1] = s[x * 4 + 1];
      row[x * 3 + 2] = s[x * 4 + 0];
    }
    fwrite(row, 1, fb.width * 3, f);
  }
  free(row);
  fclose(f);
  rename(tmp, fb.snapshot);
}

static uint64_t frames;
static bool want_graphics;  // take the VT at the first frame (not --keep-console)
static void console_graphics(void);

// Engine raster thread. The buffer is kN32 (B,G,R,A in memory on x86).
static bool present(void *user, const void *alloc, size_t row_bytes, size_t height) {
  (void)user;
  const uint8_t *src = alloc;
  // The boot log and logo stay on the text console until there is a frame
  // to replace them; only then is the VT put into graphics mode.
  if (frames == 0 && want_graphics) console_graphics();
  size_t w = row_bytes / 4;
  if (w > fb.width) w = fb.width;
  if (height > fb.height) height = fb.height;
  if (fb.mem) {
    for (size_t y = 0; y < height; y++) {
      uint8_t *d = fb.mem + y * fb.stride;
      const uint8_t *s = src + y * row_bytes;
      if (!fb.bgr) {
        memcpy(d, s, w * 4);
      } else {
        for (size_t x = 0; x < w; x++) {
          d[x * 4 + 0] = s[x * 4 + 2];
          d[x * 4 + 1] = s[x * 4 + 1];
          d[x * 4 + 2] = s[x * 4 + 0];
          d[x * 4 + 3] = 0;
        }
      }
    }
  }
  if (fb.shadow) {
    for (size_t y = 0; y < height; y++)
      memcpy(fb.shadow + y * fb.width * 4, src + y * row_bytes, w * 4);
  }
  if (frames++ == 0) {
    // Boot-relative, like the rest of the console log (docs/flutter-ui.md).
    char up[32] = "?";
    FILE *f = fopen("/proc/uptime", "r");
    if (f) {
      if (fscanf(f, "%31s", up) != 1) strcpy(up, "?");
      fclose(f);
    }
    logf_("first frame %zux%zu uptime=%s", w, height, up);
  }
  return true;
}

// ------------------------------------------------------------------ console

static int vt_fd = -1;
static long vt_kbmode = -1;

static void console_restore(void) {
  if (vt_fd < 0) return;
  ioctl(vt_fd, KDSETMODE, KD_TEXT);
  if (vt_kbmode >= 0) ioctl(vt_fd, KDSKBMODE, vt_kbmode);
  close(vt_fd);
  vt_fd = -1;
}

static void on_signal(int sig) {
  console_restore();
  signal(sig, SIG_DFL);
  raise(sig);
}

static void console_graphics(void) {
  const char *ttys[] = {"/dev/tty0", "/dev/tty1", "/dev/console"};
  for (size_t i = 0; i < sizeof ttys / sizeof ttys[0] && vt_fd < 0; i++) {
    int fd = open(ttys[i], O_RDWR | O_CLOEXEC | O_NOCTTY);
    if (fd < 0) continue;
    if (ioctl(fd, KDSETMODE, KD_GRAPHICS) < 0) {
      logf_("KDSETMODE on %s: %s", ttys[i], strerror(errno));
      close(fd);
      continue;
    }
    vt_fd = fd;
    int mode;
    if (ioctl(fd, KDGKBMODE, &mode) == 0) vt_kbmode = mode;
    if (ioctl(fd, KDSKBMODE, K_OFF) < 0) logf_("KDSKBMODE K_OFF: %s", strerror(errno));
    logf_("console %s in graphics mode", ttys[i]);
  }
  if (vt_fd < 0) {
    logf_("no VT to put in graphics mode; kernel text may draw over the app");
    return;
  }
  atexit(console_restore);
  signal(SIGTERM, on_signal);
  signal(SIGINT, on_signal);
  signal(SIGSEGV, on_signal);
  signal(SIGABRT, on_signal);
}

// -------------------------------------------------------- platform runner

typedef struct {
  FlutterTask task;
  uint64_t when;
} Pending;

static struct {
  pthread_mutex_t lock;
  Pending q[MAX_TASKS];
  size_t n;
  int wake;  // eventfd
  pthread_t main;
} runner = {.lock = PTHREAD_MUTEX_INITIALIZER, .wake = -1};

static FlutterEngine engine;

static bool on_main(void *user) {
  (void)user;
  return pthread_equal(pthread_self(), runner.main);
}

static void post_task(FlutterTask task, uint64_t when, void *user) {
  (void)user;
  pthread_mutex_lock(&runner.lock);
  if (runner.n < MAX_TASKS) {
    runner.q[runner.n++] = (Pending){task, when};
  } else {
    logf_("task queue full, dropping a task");
  }
  pthread_mutex_unlock(&runner.lock);
  uint64_t one = 1;
  if (write(runner.wake, &one, sizeof one) < 0) { /* full counter: already awake */ }
}

// Runs due tasks; returns ms until the next one (-1: none).
static int run_due_tasks(void) {
  for (;;) {
    uint64_t now = FlutterEngineGetCurrentTime();
    Pending due = {0};
    bool found = false;
    uint64_t next = UINT64_MAX;
    pthread_mutex_lock(&runner.lock);
    size_t best = SIZE_MAX;
    for (size_t i = 0; i < runner.n; i++) {
      if (runner.q[i].when <= now && (best == SIZE_MAX || runner.q[i].when < runner.q[best].when)) best = i;
    }
    if (best != SIZE_MAX) {
      due = runner.q[best];
      runner.q[best] = runner.q[--runner.n];
      found = true;
    } else {
      for (size_t i = 0; i < runner.n; i++)
        if (runner.q[i].when < next) next = runner.q[i].when;
    }
    pthread_mutex_unlock(&runner.lock);
    if (found) {
      FlutterEngineRunTask(engine, &due.task);
      continue;
    }
    if (next == UINT64_MAX) return -1;
    uint64_t ms = (next - now + 999999) / 1000000;
    return ms > 1000 ? 1000 : (int)ms;
  }
}

// ------------------------------------------------------- platform messages

static bool key_listener;

static void on_platform_message(const FlutterPlatformMessage *m, void *user) {
  (void)user;
  // Nothing on the Dart side needs an answer from us; answering every message
  // with "not implemented" (empty) keeps its futures from hanging.
  if (m->response_handle)
    FlutterEngineSendPlatformMessageResponse(engine, m->response_handle, NULL, 0);
}

static void on_channel_update(const FlutterChannelUpdate *u, void *user) {
  (void)user;
  if (strcmp(u->channel, "llmos/key") == 0) {
    key_listener = u->listening;
    logf_("llmos/key listener %s", u->listening ? "set" : "cleared");
  }
}

static uint64_t keys_sent;

static void send_key(const char *msg) {
  keys_sent++;
  FlutterPlatformMessage m = {
      .struct_size = sizeof m,
      .channel = "llmos/key",
      .message = (const uint8_t *)msg,
      .message_size = strlen(msg),
  };
  FlutterEngineResult r = FlutterEngineSendPlatformMessage(engine, &m);
  if (r != kSuccess) logf_("send key: %d", r);
}

// ------------------------------------------------------------------- input

static int inputs[MAX_INPUTS];
static int n_inputs;
static bool shift_l, shift_r, ctrl, caps;

#define BIT(a, b) (((a)[(b) / 8] >> ((b) % 8)) & 1)

static void open_keyboards(void) {
  for (int i = 0; i < 32 && n_inputs < MAX_INPUTS; i++) {
    char path[64];
    snprintf(path, sizeof path, "/dev/input/event%d", i);
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) continue;
    uint8_t ev[(EV_MAX + 7) / 8] = {0}, keys[(KEY_MAX + 7) / 8] = {0};
    char name[128] = "?";
    ioctl(fd, EVIOCGNAME(sizeof name), name);
    if (ioctl(fd, EVIOCGBIT(0, sizeof ev), ev) >= 0 && BIT(ev, EV_KEY) &&
        ioctl(fd, EVIOCGBIT(EV_KEY, sizeof keys), keys) >= 0 && BIT(keys, KEY_A) && BIT(keys, KEY_ENTER)) {
      logf_("keyboard %s (%s)", path, name);
      inputs[n_inputs++] = fd;
    } else {
      close(fd);
    }
  }
  if (n_inputs == 0) logf_("no keyboard under /dev/input");
}

// US layout: [code] = {plain, shifted}
static const char *const keymap[KEY_MAX + 1][2] = {
    [KEY_1] = {"1", "!"}, [KEY_2] = {"2", "@"}, [KEY_3] = {"3", "#"}, [KEY_4] = {"4", "$"},
    [KEY_5] = {"5", "%"}, [KEY_6] = {"6", "^"}, [KEY_7] = {"7", "&"}, [KEY_8] = {"8", "*"},
    [KEY_9] = {"9", "("}, [KEY_0] = {"0", ")"}, [KEY_MINUS] = {"-", "_"}, [KEY_EQUAL] = {"=", "+"},
    [KEY_Q] = {"q", "Q"}, [KEY_W] = {"w", "W"}, [KEY_E] = {"e", "E"}, [KEY_R] = {"r", "R"},
    [KEY_T] = {"t", "T"}, [KEY_Y] = {"y", "Y"}, [KEY_U] = {"u", "U"}, [KEY_I] = {"i", "I"},
    [KEY_O] = {"o", "O"}, [KEY_P] = {"p", "P"}, [KEY_LEFTBRACE] = {"[", "{"}, [KEY_RIGHTBRACE] = {"]", "}"},
    [KEY_A] = {"a", "A"}, [KEY_S] = {"s", "S"}, [KEY_D] = {"d", "D"}, [KEY_F] = {"f", "F"},
    [KEY_G] = {"g", "G"}, [KEY_H] = {"h", "H"}, [KEY_J] = {"j", "J"}, [KEY_K] = {"k", "K"},
    [KEY_L] = {"l", "L"}, [KEY_SEMICOLON] = {";", ":"}, [KEY_APOSTROPHE] = {"'", "\""}, [KEY_GRAVE] = {"`", "~"},
    [KEY_BACKSLASH] = {"\\", "|"}, [KEY_Z] = {"z", "Z"}, [KEY_X] = {"x", "X"}, [KEY_C] = {"c", "C"},
    [KEY_V] = {"v", "V"}, [KEY_B] = {"b", "B"}, [KEY_N] = {"n", "N"}, [KEY_M] = {"m", "M"},
    [KEY_COMMA] = {",", "<"}, [KEY_DOT] = {".", ">"}, [KEY_SLASH] = {"/", "?"}, [KEY_SPACE] = {" ", " "},
    [KEY_KPASTERISK] = {"*", "*"}, [KEY_KPMINUS] = {"-", "-"}, [KEY_KPPLUS] = {"+", "+"},
    [KEY_KPSLASH] = {"/", "/"}, [KEY_KPDOT] = {".", "."}, [KEY_KP0] = {"0", "0"}, [KEY_KP1] = {"1", "1"},
    [KEY_KP2] = {"2", "2"}, [KEY_KP3] = {"3", "3"}, [KEY_KP4] = {"4", "4"}, [KEY_KP5] = {"5", "5"},
    [KEY_KP6] = {"6", "6"}, [KEY_KP7] = {"7", "7"}, [KEY_KP8] = {"8", "8"}, [KEY_KP9] = {"9", "9"},
};

static const char *special(int code) {
  switch (code) {
    case KEY_ENTER: case KEY_KPENTER: return "Enter";
    case KEY_BACKSPACE: return "Backspace";
    case KEY_DELETE: return "Delete";
    case KEY_LEFT: return "Left";
    case KEY_RIGHT: return "Right";
    case KEY_UP: return "Up";
    case KEY_DOWN: return "Down";
    case KEY_HOME: return "Home";
    case KEY_END: return "End";
    case KEY_PAGEUP: return "PageUp";
    case KEY_PAGEDOWN: return "PageDown";
    case KEY_ESC: return "Escape";
    case KEY_TAB: return "Tab";
    case KEY_HANGEUL: case KEY_RIGHTALT: return "HanEng";
    default: return NULL;
  }
}

static void on_key(int code, int value) {
  bool down = value != 0;  // 1 press, 2 autorepeat
  switch (code) {
    case KEY_LEFTSHIFT: shift_l = down; return;
    case KEY_RIGHTSHIFT: shift_r = down; return;
    case KEY_LEFTCTRL: case KEY_RIGHTCTRL: ctrl = down; return;
    case KEY_CAPSLOCK: if (value == 1) caps = !caps; return;
  }
  if (!down) return;
  bool shift = shift_l || shift_r;
  char msg[64];
  if (code == KEY_SPACE && shift) {
    send_key("k:HanEng");
    return;
  }
  const char *s = special(code);
  if (s) {
    snprintf(msg, sizeof msg, "k:%s", s);
    send_key(msg);
    return;
  }
  if (code <= KEY_MAX && keymap[code][0]) {
    const char *c = keymap[code][0];
    bool letter = c[0] >= 'a' && c[0] <= 'z' && c[1] == 0;
    bool up = letter ? (shift != caps) : shift;
    if (ctrl && letter) {
      snprintf(msg, sizeof msg, "k:Ctrl+%c", c[0]);
    } else {
      snprintf(msg, sizeof msg, "c:%s", keymap[code][up ? 1 : 0]);
    }
    send_key(msg);
  }
}

static void read_input(int fd) {
  struct input_event ev[32];
  for (;;) {
    ssize_t n = read(fd, ev, sizeof ev);
    if (n <= 0) return;
    for (size_t i = 0; i < (size_t)n / sizeof ev[0]; i++)
      if (ev[i].type == EV_KEY) on_key(ev[i].code, ev[i].value);
  }
}

static char stdin_buf[4096];
static size_t stdin_len;
static bool stdin_open = true;
static bool quit_asked;

// One message per line; "\n" inside a "c:" line is not possible, use k:Enter.
static void read_stdin(void) {
  ssize_t n = read(0, stdin_buf + stdin_len, sizeof stdin_buf - 1 - stdin_len);
  if (n <= 0) {
    stdin_open = false;
    return;
  }
  stdin_len += n;
  char *start = stdin_buf, *nl;
  while ((nl = memchr(start, '\n', stdin_buf + stdin_len - start))) {
    *nl = 0;
    if (nl > start && nl[-1] == '\r') nl[-1] = 0;
    if (strncmp(start, "c:", 2) == 0 || strncmp(start, "k:", 2) == 0 ||
        strncmp(start, "a:", 2) == 0)
      send_key(start);
    else if (strcmp(start, "q:") == 0) quit_asked = true;
    start = nl + 1;
  }
  stdin_len = stdin_buf + stdin_len - start;
  memmove(stdin_buf, start, stdin_len);
  if (stdin_len == sizeof stdin_buf - 1) stdin_len = 0;
}

// -------------------------------------------------------------------- main

static void on_log(const char *tag, const char *message, void *user) {
  (void)user;
  fprintf(stderr, "[%s] %s\n", tag, message);
}

static void usage(void) {
  fputs("usage: flutter_fb --assets DIR --icu FILE [--aot APP.so] [--fb DEV] [--headless]\n"
        "                  [--snapshot F.ppm]\n"
        "                  [--size WxH] [--ratio R] [--exit-after-ms N] [--keep-console]\n"
        "                  [--stats] [-- engine switches]\n",
        stderr);
  exit(2);
}

int main(int argc, char **argv) {
  const char *assets = NULL, *icu = NULL, *aot = NULL, *fbdev = "/dev/fb0";
  bool headless = false, keep_console = false, stats = false;
  uint32_t w = 800, h = 600;
  double ratio = 1.0;
  long exit_after_ms = 0;
  int sw_argc = 1;
  const char *sw_argv[64] = {"flutter_fb"};

  for (int i = 1; i < argc; i++) {
    const char *a = argv[i];
    const char *v = i + 1 < argc ? argv[i + 1] : NULL;
    if (!strcmp(a, "--assets") && v) assets = argv[++i];
    else if (!strcmp(a, "--icu") && v) icu = argv[++i];
    else if (!strcmp(a, "--aot") && v) aot = argv[++i];
    else if (!strcmp(a, "--fb") && v) fbdev = argv[++i];
    else if (!strcmp(a, "--snapshot") && v) fb.snapshot = argv[++i];
    else if (!strcmp(a, "--size") && v) { sscanf(argv[++i], "%ux%u", &w, &h); }
    else if (!strcmp(a, "--ratio") && v) ratio = atof(argv[++i]);
    else if (!strcmp(a, "--exit-after-ms") && v) exit_after_ms = atol(argv[++i]);
    else if (!strcmp(a, "--headless")) headless = true;
    else if (!strcmp(a, "--keep-console")) keep_console = true;
    else if (!strcmp(a, "--stats")) stats = true;
    else if (!strcmp(a, "--")) {
      for (i++; i < argc && sw_argc < 63; i++) sw_argv[sw_argc++] = argv[i];
    } else usage();
  }
  if (!assets || !icu) usage();

  if (headless || !fb_open(fbdev)) {
    fb.width = w;
    fb.height = h;
    logf_("headless %ux%u", w, h);
  }
  if (fb.snapshot) fb.shadow = calloc((size_t)fb.width * fb.height, 4);
  if (!headless) open_keyboards();
  want_graphics = fb.mem && !keep_console;

  runner.main = pthread_self();
  runner.wake = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);

  FlutterRendererConfig rc = {.type = kSoftware};
  rc.software.struct_size = sizeof rc.software;
  rc.software.surface_present_callback = present;

  FlutterTaskRunnerDescription platform = {
      .struct_size = sizeof platform,
      .user_data = NULL,
      .runs_task_on_current_thread_callback = on_main,
      .post_task_callback = post_task,
      .identifier = 1,
  };
  FlutterCustomTaskRunners runners = {
      .struct_size = sizeof runners,
      .platform_task_runner = &platform,
  };

  FlutterProjectArgs args = {
      .struct_size = sizeof args,
      .assets_path = assets,
      .icu_data_path = icu,
      .command_line_argc = sw_argc,
      .command_line_argv = sw_argv,
      .platform_message_callback = on_platform_message,
      .custom_task_runners = &runners,
      .log_message_callback = on_log,
      .log_tag = "llmos_ui",
      .channel_update_callback = on_channel_update,
  };

  // A release (AOT) engine runs compiled code from an ELF made by
  // gen_snapshot (docs/flutter-ui.md, "release AOT"); a debug engine ignores
  // this and runs kernel_blob.bin from the assets.
  FlutterEngineAOTData aot_data = NULL;
  if (aot) {
    if (!FlutterEngineRunsAOTCompiledDartCode()) {
      logf_("--aot given but this engine is not a release/profile build");
      return 1;
    }
    FlutterEngineAOTDataSource src = {.type = kFlutterEngineAOTDataSourceTypeElfPath,
                                      .elf_path = aot};
    if (FlutterEngineCreateAOTData(&src, &aot_data) != kSuccess) {
      logf_("cannot load AOT ELF %s", aot);
      return 1;
    }
    args.aot_data = aot_data;
  }

  FlutterEngineResult r = FlutterEngineRun(FLUTTER_ENGINE_VERSION, &rc, &args, NULL, &engine);
  if (r != kSuccess || !engine) {
    logf_("FlutterEngineRun failed: %d", r);
    return 1;
  }
  logf_("engine running");

  FlutterWindowMetricsEvent wm = {
      .struct_size = sizeof wm,
      .width = fb.width,
      .height = fb.height,
      .pixel_ratio = ratio,
      .display_id = 0,
      .view_id = 0,
  };
  FlutterEngineSendWindowMetricsEvent(engine, &wm);

  struct timespec t0;
  clock_gettime(CLOCK_MONOTONIC, &t0);
  struct timespec last_snap = t0, last_stats = t0;
  uint64_t stats_frames = 0, stats_keys = 0;

  for (;;) {
    int timeout = run_due_tasks();
    struct pollfd p[MAX_INPUTS + 2];
    int np = 0;
    p[np++] = (struct pollfd){.fd = runner.wake, .events = POLLIN};
    if (stdin_open) p[np++] = (struct pollfd){.fd = 0, .events = POLLIN};
    int first_input = np;
    for (int i = 0; i < n_inputs; i++) p[np++] = (struct pollfd){.fd = inputs[i], .events = POLLIN};
    if (fb.snapshot && (timeout < 0 || timeout > 250)) timeout = 250;
    if (exit_after_ms && (timeout < 0 || timeout > 100)) timeout = 100;

    if (poll(p, np, timeout) > 0) {
      if (p[0].revents & POLLIN) {
        uint64_t v;
        if (read(runner.wake, &v, sizeof v) < 0) { /* spurious */ }
      }
      if (stdin_open && (p[1].revents & (POLLIN | POLLHUP))) read_stdin();
      for (int i = first_input; i < np; i++)
        if (p[i].revents & POLLIN) read_input(p[i].fd);
    }

    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    long since_snap = (now.tv_sec - last_snap.tv_sec) * 1000 + (now.tv_nsec - last_snap.tv_nsec) / 1000000;
    if (fb.snapshot && since_snap >= 500) {
      write_ppm();
      last_snap = now;
    }
    long since_stats = (now.tv_sec - last_stats.tv_sec) * 1000 + (now.tv_nsec - last_stats.tv_nsec) / 1000000;
    if (stats && since_stats >= 5000) {
      if (frames != stats_frames || keys_sent != stats_keys)
        logf_("stats frames=%llu keys=%llu", (unsigned long long)frames, (unsigned long long)keys_sent);
      stats_frames = frames;
      stats_keys = keys_sent;
      last_stats = now;
    }
    long elapsed = (now.tv_sec - t0.tv_sec) * 1000 + (now.tv_nsec - t0.tv_nsec) / 1000000;
    if (quit_asked) {
      logf_("quit asked after %ld ms, %llu frames", elapsed, (unsigned long long)frames);
      FlutterEngineShutdown(engine);
      return 0;
    }
    if (exit_after_ms && elapsed >= exit_after_ms) {
      write_ppm();
      logf_("exit after %ld ms, %llu frames", elapsed, (unsigned long long)frames);
      FlutterEngineShutdown(engine);
      return 0;
    }
  }
}
