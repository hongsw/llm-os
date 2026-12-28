// llmos_sound: the only program that opens a sound device
// (docs/device-connections.ko.md section 5, app/lib/llmos/devices/alsa.ex).
//
//   llmos_sound watch                              what is plugged in, and every change
//   llmos_sound record|play CARD DEV INODE RATE    one use of one device
//   llmos_sound kill PID                           one of these that hangs
//
// It speaks to beam.smp on stdin and stdout, each message with its length in
// two bytes before it (Erlang's {packet, 2}), the first byte says what it is.
//
//   from here  D lines  "INODE CARD DEV c|p usb|virtual|builtin NAME\n", all there is now
//              O        the device is open
//              S pcm    recorded
//              R u32    bytes of P that the device took in
//              Q u32    all was heard: ms
//              X u32    closed: ms heard; the program ends
//              E u32 text  failed: ms heard, "removed" or an errno; it ends
//   to here    P pcm    to play
//              F        no more comes: play to the end
//              C        close now, drop what is left
//
// PCM on both sides is 16 bit, big-endian, one channel, RATE. The device gets
// what it can do; the difference is converted here. No sound is kept, and
// none is written anywhere but to the other side.
//
// The kernel's own interface (sound/asound.h), no libasound: that one loads
// plugins and configuration at run time, which this image has no loader for.
//
// Started as root it opens the device and the card's mixer, and then gives
// everything up: an empty root directory, a user of its own, no new
// privileges. It ends when stdin closes.

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <linux/netlink.h>
#include <math.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <sound/asound.h>
#include <sound/tlv.h>

#define EMPTY_ROOT "/opt/sound/empty"
#define SOUND_UID 901

// ------------------------------------------------------------- the other side

static uint8_t outbuf[65536];
static size_t outlen;

static void flush_out(void) {
  size_t at = 0;
  while (at < outlen) {
    ssize_t n = write(1, outbuf + at, outlen - at);
    if (n > 0) at += n;
    else if (n < 0 && errno == EINTR) continue;
    else if (n < 0 && errno == EAGAIN) break;
    else _exit(0);  // nobody is there
  }
  memmove(outbuf, outbuf + at, outlen - at);
  outlen -= at;
}

// Sound that the other side does not take is dropped, anything else is kept.
static void tell(char type, const void *data, size_t len) {
  if (len + 1 > 65535) len = 65534;
  size_t limit = type == 'S' ? sizeof outbuf / 4 : sizeof outbuf;
  if (outlen + len + 3 > limit) {
    if (type == 'S') return;
    _exit(1);
  }
  uint8_t *p = outbuf + outlen;
  p[0] = (len + 1) >> 8;
  p[1] = (len + 1) & 255;
  p[2] = type;
  if (len) memcpy(p + 3, data, len);
  outlen += len + 3;
  flush_out();
}

static void tell_u32(char type, uint32_t v) {
  v = htonl(v);
  tell(type, &v, 4);
}

static void finish_out(void) {
  for (int i = 0; i < 20 && outlen; i++) {
    struct pollfd p = {1, POLLOUT, 0};
    poll(&p, 1, 5);
    flush_out();
  }
}

static uint32_t heard;  // ms, when it was last asked

static _Noreturn void failed(int err) {
  const char *why = err == ENODEV || err == ENOENT || err == ENXIO || err == EBADFD ? "removed" : strerror(err);
  char m[128];
  uint32_t ms = htonl(heard);
  memcpy(m, &ms, 4);
  tell('E', m, 4 + (size_t)snprintf(m + 4, sizeof m - 4, "%s", why));
  finish_out();
  _exit(1);
}

static const char *asound = "/proc/asound";
static int dev_snd = -1;

static int64_t now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1000LL + t.tv_nsec / 1000000;
}

// Only what is open already stays usable. `in_use`: this is the process that
// holds a device, and it opens nothing any more, neither a file nor a socket
// (poll() needs the limit to be 3 as well).
static void give_up_privileges(int in_use) {
  struct rlimit none = {0, 0}, three = {3, 3};
  setrlimit(RLIMIT_CORE, &none);
  if (in_use && setrlimit(RLIMIT_NOFILE, &three)) failed(errno);
  // A network of its own, with nothing in it, once the kernel has that.
  unshare(CLONE_NEWNET);
  if (geteuid() != 0) return;  // a developer's machine
  if (!in_use) asound = "";
  // The other one sees what the kernel says about sound, not its command line.
  if (chroot(in_use ? EMPTY_ROOT : "/proc/asound") || chdir("/") || setgroups(0, NULL) ||
      setresgid(SOUND_UID, SOUND_UID, SOUND_UID) || setresuid(SOUND_UID, SOUND_UID, SOUND_UID) ||
      prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0))
    failed(errno);
}

// ----------------------------------------------------------------- the list

static int in_a_vm(void) {
#if defined(__x86_64__) || defined(__i386__)
  uint32_t a = 1, b, c, d;
  __asm__ volatile("cpuid" : "+a"(a), "=b"(b), "=c"(c), "=d"(d));
  return c >> 31 & 1;
#else
  return 0;
#endif
}

// "HDA Intel PCH" of " 0 [PCH            ]: HDA-Intel - HDA Intel PCH"
static void card_name(int card, char *out, size_t size) {
  snprintf(out, size, "sound card %d", card);
  char path[64];
  snprintf(path, sizeof path, "%s/cards", asound);
  FILE *f = fopen(path, "re");
  if (!f) return;
  char line[256];
  while (fgets(line, sizeof line, f)) {
    int n;
    char *name = strstr(line, "]: ");
    if (!name || sscanf(line, " %d [", &n) != 1 || n != card) continue;
    char *dash = strstr(name, " - ");
    name = dash ? dash + 3 : name + 3;
    name[strcspn(name, "\n")] = 0;
    if (*name) snprintf(out, size, "%s", name);
    break;
  }
  fclose(f);
}

// All PCM devices, from lines like
// "00-00: ALC256 Analog : ALC256 Analog : playback 1 : capture 1"
static size_t scan(char *out, size_t size) {
  size_t len = 0;
  char line[512];
  snprintf(line, sizeof line, "%s/pcm", asound);
  FILE *f = fopen(line, "re");
  if (!f) return 0;
  int vm = in_a_vm();
  while (fgets(line, sizeof line, f)) {
    int card, dev;
    if (sscanf(line, "%d-%d:", &card, &dev) != 2) continue;
    line[strcspn(line, "\n")] = 0;
    char name[128], full[256], path[64];
    card_name(card, name, sizeof name);
    char *pcm = strchr(line, ':') + 1;
    while (*pcm == ' ') pcm++;
    char *end = strstr(pcm, " : ");
    int pcm_len = end ? (int)(end - pcm) : 0;
    if (pcm_len > 0 && strncmp(pcm, name, pcm_len) != 0) snprintf(full, sizeof full, "%s: %.*s", name, pcm_len, pcm);
    else snprintf(full, sizeof full, "%s", name);
    for (char *p = full; *p; p++)
      if ((unsigned char)*p < 32) *p = ' ';
    snprintf(path, sizeof path, "%s/card%d/usbid", asound, card);
    const char *where = access(path, F_OK) == 0 ? "usb" : vm ? "virtual" : "builtin";
    for (const char *k = "cp"; *k; k++) {
      if (!strstr(line, *k == 'c' ? ": capture" : ": playback")) continue;
      struct stat st;
      // Its inode is its name: the kernel gives the next device another one.
      snprintf(path, sizeof path, "pcmC%dD%d%c", card, dev, *k);
      if (fstatat(dev_snd, path, &st, AT_SYMLINK_NOFOLLOW)) continue;
      int n = snprintf(out + len, size - len, "%llu %d %d %c %s %s\n", (unsigned long long)st.st_ino, card, dev, *k,
                       where, full);
      if (n < 0 || (size_t)n >= size - len) break;
      len += n;
    }
  }
  fclose(f);
  return len;
}

static int watch(void) {
  // The kernel says when a device comes or goes. Without that, look again
  // every second.
  int nl = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, NETLINK_KOBJECT_UEVENT);
  struct sockaddr_nl a = {.nl_family = AF_NETLINK, .nl_groups = 1};
  if (nl >= 0 && bind(nl, (struct sockaddr *)&a, sizeof a)) {
    close(nl);
    nl = -1;
  }
  dev_snd = open("/dev/snd", O_PATH | O_DIRECTORY | O_CLOEXEC);
  // No /dev/snd or no /proc/asound: a kernel without sound. Nothing will come.
  if (dev_snd < 0 || access(asound, F_OK)) {
    tell('D', NULL, 0);
    for (char c; read(0, &c, 1) > 0;) {}
    return 0;
  }
  give_up_privileges(0);
  static char last[32768], cur[32768];
  size_t last_len = 0;
  int first = 1, wait = -1;
  for (;;) {
    if (first || wait >= 0) {
      size_t n = scan(cur, sizeof cur);
      if (first || n != last_len || memcmp(cur, last, n)) tell('D', cur, n);
      memcpy(last, cur, n);
      last_len = n;
      first = 0;
    }
    wait = nl < 0 ? 1000 : -1;
    struct pollfd p[2] = {{0, POLLIN, 0}, {nl, POLLIN, 0}};
    int64_t until = 0;
    for (;;) {
      int left = until ? (int)(until - now_ms()) : wait;
      if (until && left <= 0) break;
      int n = poll(p, 2, left);
      if (n < 0 && errno != EINTR) return 1;
      if (n == 0) break;
      if (p[0].revents) return 0;  // stdin closed; nothing is ever sent
      if (n > 0 && p[1].revents) {
        char ev[4096];
        ssize_t r;
        int sound = 0;
        while ((r = recv(nl, ev, sizeof ev, 0)) > 0 || (r < 0 && errno == ENOBUFS)) {
          if (r < 0 || memmem(ev, r, "SUBSYSTEM=sound", 15)) sound = 1;
        }
        // One plug is a handful of events: look once they have passed.
        if (sound && !until) until = now_ms() + 10;
      }
    }
    wait = 0;
  }
}

// ---------------------------------------------------------------- the mixer

static int64_t db_value(int ctl, struct snd_ctl_elem_info *info) {
  long min = info->value.integer.min, max = info->value.integer.max;
  // struct snd_ctl_tlv: numid, length, then what the control says of itself.
  unsigned int tlv[2 + 64] = {info->id.numid, 64 * sizeof(int)}, *d = tlv + 2;
  if (info->access & SNDRV_CTL_ELEM_ACCESS_TLV_READ && !ioctl(ctl, SNDRV_CTL_IOCTL_TLV_READ, tlv)) {
    int lo = (int)d[2];
    // 0.01 dB. DB_SCALE: the lowest value and a step; DB_MINMAX: both ends.
    if (d[0] == SNDRV_CTL_TLVT_DB_SCALE && (d[3] & 0xffff)) {
      long v = min + (0 - lo) / (long)(d[3] & 0xffff);
      return v < min ? min : v > max ? max : v;
    }
    if ((d[0] == SNDRV_CTL_TLVT_DB_MINMAX || d[0] == SNDRV_CTL_TLVT_DB_MINMAX_MUTE) && (int)d[3] > lo) {
      long v = min + (max - min) * (long)(0 - lo) / ((int)d[3] - lo);
      return v < min ? min : v > max ? max : v;
    }
  }
  return min + (max - min) * 3 / 4;
}

// A card starts muted, and there is no other mixer here. Each use sets what
// is on the way of the sound to 0 dB and on. "Mic Playback" and the like,
// which would send a microphone straight to the speaker, are left as they are.
static void open_mixer(int ctl, int capture) {
  static const char *const out[] = {"Master", "PCM", "Front", "Speaker", "Headphone", "Headset", "Line Out", "Digital", NULL};
  struct snd_ctl_elem_list list = {0};
  if (ioctl(ctl, SNDRV_CTL_IOCTL_ELEM_LIST, &list) || !list.count || list.count > 4096) return;
  struct snd_ctl_elem_id *ids = calloc(list.count, sizeof *ids);
  if (!ids) return;
  list.space = list.count;
  list.pids = ids;
  if (ioctl(ctl, SNDRV_CTL_IOCTL_ELEM_LIST, &list)) list.used = 0;
  for (unsigned i = 0; i < list.used; i++) {
    const char *name = (const char *)ids[i].name;
    if (ids[i].iface != SNDRV_CTL_ELEM_IFACE_MIXER) continue;
    int on = strstr(name, capture ? "Capture Switch" : "Playback Switch") != NULL;
    int volume = strstr(name, capture ? "Capture Volume" : "Playback Volume") != NULL;
    if (!on && !volume) continue;
    int wanted = capture;
    for (const char *const *o = out; !capture && *o; o++) wanted |= strncmp(name, *o, strlen(*o)) == 0;
    if (!wanted) continue;
    struct snd_ctl_elem_info info = {.id = ids[i]};
    if (ioctl(ctl, SNDRV_CTL_IOCTL_ELEM_INFO, &info) || !(info.access & SNDRV_CTL_ELEM_ACCESS_WRITE)) continue;
    if (info.type != SNDRV_CTL_ELEM_TYPE_BOOLEAN && info.type != SNDRV_CTL_ELEM_TYPE_INTEGER) continue;
    struct snd_ctl_elem_value v = {.id = ids[i]};
    long set = on ? 1 : (long)db_value(ctl, &info);
    for (unsigned c = 0; c < info.count && c < 128; c++) v.value.integer.value[c] = set;
    ioctl(ctl, SNDRV_CTL_IOCTL_ELEM_WRITE, &v);
  }
  free(ids);
}

// ------------------------------------------------------- what the device does

struct pcm {
  int fd, capture;
  snd_pcm_format_t format;
  unsigned rate, channels, bytes;  // bytes: of one sample
  snd_pcm_uframes_t buffer, period;
};

static struct snd_interval *interval(struct snd_pcm_hw_params *p, int k) {
  return &p->intervals[k - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL];
}

static void any(struct snd_pcm_hw_params *p) {
  memset(p, 0, sizeof *p);
  for (int i = 0; i <= SNDRV_PCM_HW_PARAM_LAST_MASK - SNDRV_PCM_HW_PARAM_FIRST_MASK; i++)
    memset(p->masks[i].bits, 0xff, sizeof p->masks[i].bits);
  for (int i = 0; i <= SNDRV_PCM_HW_PARAM_LAST_INTERVAL - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL; i++)
    p->intervals[i].max = UINT_MAX;
  p->rmask = ~0U;
  p->info = ~0U;
}

static void only(struct snd_pcm_hw_params *p, int k, unsigned v) {
  struct snd_mask *m = &p->masks[k - SNDRV_PCM_HW_PARAM_FIRST_MASK];
  memset(m->bits, 0, sizeof m->bits);
  m->bits[v >> 5] = 1U << (v & 31);
}

static void range(struct snd_pcm_hw_params *p, int k, unsigned lo, unsigned hi) {
  *interval(p, k) = (struct snd_interval){.min = lo, .max = hi, .integer = 1};
}

static int possible(int fd, const struct snd_pcm_hw_params *p) {
  struct snd_pcm_hw_params q = *p;
  return ioctl(fd, SNDRV_PCM_IOCTL_HW_REFINE, &q) == 0;
}

// The nearest the device has to what is asked: the same rate if it can, one
// channel if it can, short periods and a buffer of at most 80 ms.
static int choose(struct pcm *s, unsigned rate) {
  static const snd_pcm_format_t formats[] = {SNDRV_PCM_FORMAT_S16_LE, SNDRV_PCM_FORMAT_S32_LE, SNDRV_PCM_FORMAT_S24_3LE};
  static const unsigned sizes[] = {2, 4, 3};
  const unsigned rates[] = {rate, 48000, 44100, 32000, 96000}, channels[] = {1, 2, 4, 6, 8};
  struct snd_pcm_hw_params p;
  for (int f = 0; f < 3; f++)
    for (int r = 0; r < 5; r++)
      for (int c = 0; c < 5; c++) {
        any(&p);
        only(&p, SNDRV_PCM_HW_PARAM_ACCESS, SNDRV_PCM_ACCESS_RW_INTERLEAVED);
        only(&p, SNDRV_PCM_HW_PARAM_FORMAT, formats[f]);
        range(&p, SNDRV_PCM_HW_PARAM_RATE, rates[r], rates[r]);
        range(&p, SNDRV_PCM_HW_PARAM_CHANNELS, channels[c], channels[c]);
        if (!possible(s->fd, &p)) continue;
        s->format = formats[f];
        s->bytes = sizes[f];
        s->rate = rates[r];
        s->channels = channels[c];
        struct snd_pcm_hw_params q = p;
        range(&q, SNDRV_PCM_HW_PARAM_PERIOD_SIZE, s->rate / 200, s->rate / 80);
        if (possible(s->fd, &q)) p = q; else q = p;
        range(&q, SNDRV_PCM_HW_PARAM_BUFFER_SIZE, s->rate / 25, s->rate * 2 / 25);
        if (possible(s->fd, &q)) p = q;
        if (ioctl(s->fd, SNDRV_PCM_IOCTL_HW_PARAMS, &p)) return errno;
        s->period = interval(&p, SNDRV_PCM_HW_PARAM_PERIOD_SIZE)->min;
        s->buffer = interval(&p, SNDRV_PCM_HW_PARAM_BUFFER_SIZE)->min;

        struct snd_pcm_sw_params sw = {.period_step = 1, .avail_min = s->period, .xfer_align = 1};
        sw.start_threshold = s->capture ? 1 : s->buffer / 2;
        sw.stop_threshold = s->buffer;
        // First to learn the boundary, then to have what was played turned
        // into silence, so that a late writer is not heard twice.
        if (ioctl(s->fd, SNDRV_PCM_IOCTL_SW_PARAMS, &sw)) return errno;
        if (!s->capture) {
          sw.silence_size = sw.boundary;
          ioctl(s->fd, SNDRV_PCM_IOCTL_SW_PARAMS, &sw);
        }
        return ioctl(s->fd, SNDRV_PCM_IOCTL_PREPARE) ? errno : 0;
      }
  return EINVAL;
}

static float get_sample(const struct pcm *s, const uint8_t *p) {
  int32_t v;
  if (s->bytes == 2) v = (int32_t)((uint32_t)p[1] << 24 | (uint32_t)p[0] << 16);
  else if (s->bytes == 3) v = (int32_t)((uint32_t)p[2] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[0] << 8);
  else v = (int32_t)((uint32_t)p[3] << 24 | (uint32_t)p[2] << 16 | (uint32_t)p[1] << 8 | p[0]);
  return v / 2147483648.0f;
}

static void put_sample(const struct pcm *s, uint8_t *p, float x) {
  if (s->bytes == 2) {
    long v = lrintf(x * 32768.0f);
    v = v > 32767 ? 32767 : v < -32768 ? -32768 : v;
    p[0] = v & 255;
    p[1] = v >> 8 & 255;
    return;
  }
  long v = lrintf(x * 8388608.0f);
  v = v > 8388607 ? 8388607 : v < -8388608 ? -8388608 : v;
  if (s->bytes == 4) *p++ = 0;
  p[0] = v & 255;
  p[1] = v >> 8 & 255;
  p[2] = v >> 16 & 255;
}

// ------------------------------------------------------------- another rate

// out/in = up/down. A windowed sinc, one row of `taps` for each of the `up`
// places an output sample can have between two input samples.
static struct {
  int up, down, taps, phase, fill;
  float *h, *x;
} rs;

static void resample_to(unsigned in, unsigned out) {
  unsigned a = in, b = out;
  while (b) {
    unsigned t = a % b;
    a = b;
    b = t;
  }
  rs.up = out / a;
  rs.down = in / a;
  if (rs.up == rs.down) return;
  double cut = 0.92 * (out < in ? (double)out / in : 1.0);
  rs.taps = 2 * (int)ceil(16 / cut);
  rs.h = malloc(sizeof(float) * rs.up * rs.taps);
  rs.x = calloc(rs.taps + 16384, sizeof(float));
  if (!rs.h || !rs.x) failed(ENOMEM);
  rs.fill = rs.taps - 1;
  for (int p = 0; p < rs.up; p++) {
    double sum = 0;
    for (int k = 0; k < rs.taps; k++) {
      double t = k - rs.taps / 2.0 + 1 - (double)p / rs.up, w = t / (rs.taps / 2.0);
      double sinc = t == 0 ? cut : sin(M_PI * cut * t) / (M_PI * t);
      double win = fabs(w) >= 1 ? 0 : 0.42 + 0.5 * cos(M_PI * w) + 0.08 * cos(2 * M_PI * w);
      sum += rs.h[p * rs.taps + k] = sinc * win;
    }
    for (int k = 0; k < rs.taps; k++) rs.h[p * rs.taps + k] /= sum;
  }
}

// At most 8192 samples in. The number of samples out.
static int resample(const float *in, int n, float *out) {
  if (rs.up == rs.down) {
    memcpy(out, in, n * sizeof *in);
    return n;
  }
  memcpy(rs.x + rs.fill, in, n * sizeof *in);
  rs.fill += n;
  int at = 0, made = 0;
  while (at + rs.taps <= rs.fill) {
    const float *h = rs.h + rs.phase * rs.taps, *x = rs.x + at;
    float y = 0;
    for (int k = 0; k < rs.taps; k++) y += h[k] * x[k];
    out[made++] = y;
    rs.phase += rs.down;
    at += rs.phase / rs.up;
    rs.phase %= rs.up;
  }
  // When going down fast the next place may lie beyond what is here.
  if (at > rs.fill) {
    rs.phase += (at - rs.fill) * rs.up;
    at = rs.fill;
  }
  memmove(rs.x, rs.x + at, (rs.fill - at) * sizeof *rs.x);
  rs.fill -= at;
  return made;
}

// ------------------------------------------------------------------ one use

static uint8_t inbuf[65536 + 2];
static size_t inlen;

static uint8_t dev[1 << 20];           // for the device, in its format
static size_t dev_at, dev_len;
static uint8_t queue[1 << 16];         // from the app, not converted yet
static size_t queue_len;

static struct pcm s;
static unsigned app_rate;
static uint64_t in_samples, out_frames;  // converted, given to the device
static int64_t idle_since;
static int finishing, flushed, draining;

// A device that was pulled out does not say any more; then it is as of the
// last time.
static uint32_t heard_ms(void) {
  snd_pcm_sframes_t delay = 0;
  struct snd_pcm_status st = {0};
  if (!s.capture) {
    if (ioctl(s.fd, SNDRV_PCM_IOCTL_STATUS, &st) || st.state == SNDRV_PCM_STATE_DISCONNECTED) return heard;
    if (st.state == SNDRV_PCM_STATE_PREPARED) delay = s.buffer - st.avail;
    else if (st.state == SNDRV_PCM_STATE_RUNNING || st.state == SNDRV_PCM_STATE_DRAINING) {
      if (ioctl(s.fd, SNDRV_PCM_IOCTL_DELAY, &delay)) delay = 0;
    }
  }
  if (delay < 0) delay = 0;
  uint64_t f = (uint64_t)delay > out_frames ? 0 : out_frames - delay;
  uint64_t ms = f * 1000 / s.rate, all = in_samples * 1000 / app_rate;
  return heard = ms > all ? all : ms;
}

static _Noreturn void close_now(void) {
  // Asked before the stop, which forgets where it was.
  uint32_t ms = heard_ms();
  ioctl(s.fd, SNDRV_PCM_IOCTL_DROP);
  close(s.fd);
  tell_u32('X', ms);
  finish_out();
  _exit(0);
}

static void convert(void) {
  static float in[8192], out[8192 * 8];
  size_t n = queue_len / 2;
  if (n > 480) n = 480;
  if (n) {
    for (size_t i = 0; i < n; i++) in[i] = (int16_t)(queue[2 * i] << 8 | queue[2 * i + 1]) / 32768.0f;
    memmove(queue, queue + 2 * n, queue_len - 2 * n);
    queue_len -= 2 * n;
    in_samples += n;
    tell_u32('R', 2 * n);
  } else if (finishing && !flushed) {
    // The end of the sound is still inside the filter. And a virtual sound
    // card drops what it has not passed on yet when it is closed (QEMU: the
    // last 30 to 150 ms), so there it gets silence to drop.
    flushed = 1;
    n = rs.up == rs.down ? 0 : rs.taps / 2;
    if (in_a_vm()) n += app_rate / 10;
    memset(in, 0, n * sizeof *in);
  }
  int made = resample(in, n, out);
  dev_at = 0;
  dev_len = (size_t)made * s.channels * s.bytes;
  for (int i = 0; i < made; i++)
    for (unsigned c = 0; c < s.channels; c++) put_sample(&s, dev + (i * s.channels + c) * s.bytes, out[i]);
}

static void play(void) {
  size_t frame = s.channels * s.bytes;
  for (;;) {
    if (dev_at == dev_len) {
      if (!queue_len && !(finishing && !flushed)) break;
      convert();
      if (!dev_len) continue;
    }
    struct snd_xferi x = {.buf = dev + dev_at, .frames = (dev_len - dev_at) / frame};
    if (ioctl(s.fd, SNDRV_PCM_IOCTL_WRITEI_FRAMES, &x)) {
      if (errno == EAGAIN) return;
      // The app was late and the device ran dry: go on from here.
      if (errno == EPIPE || errno == ESTRPIPE) {
        if (ioctl(s.fd, SNDRV_PCM_IOCTL_PREPARE)) failed(errno);
        continue;
      }
      failed(errno);
    }
    out_frames += x.result;
    dev_at += x.result * frame;
    idle_since = now_ms();
  }
  if (finishing && !draining) {
    draining = 1;
    if (!out_frames) return;
    // Less than what starts it by itself.
    ioctl(s.fd, SNDRV_PCM_IOCTL_START);
    if (ioctl(s.fd, SNDRV_PCM_IOCTL_DRAIN) && errno != EAGAIN && errno != EPIPE && errno != EBADFD) failed(errno);
  }
}

static int drained(void) {
  struct snd_pcm_status st = {0};
  if (!out_frames) return 1;
  if (ioctl(s.fd, SNDRV_PCM_IOCTL_STATUS, &st)) failed(errno);
  if (st.state == SNDRV_PCM_STATE_DISCONNECTED) failed(ENODEV);
  return st.state != SNDRV_PCM_STATE_DRAINING && st.state != SNDRV_PCM_STATE_RUNNING;
}

static void record(void) {
  static uint8_t raw[1 << 18];
  static float in[8192], out[8192 * 8];
  static uint8_t pcm[8192 * 2];
  size_t frame = s.channels * s.bytes;
  for (;;) {
    struct snd_xferi x = {.buf = raw, .frames = 2048};
    if (ioctl(s.fd, SNDRV_PCM_IOCTL_READI_FRAMES, &x)) {
      if (errno == EAGAIN) return;
      if (errno != EPIPE && errno != ESTRPIPE) failed(errno);
      if (ioctl(s.fd, SNDRV_PCM_IOCTL_PREPARE) || ioctl(s.fd, SNDRV_PCM_IOCTL_START)) failed(errno);
      return;
    }
    if (x.result <= 0) return;
    for (int i = 0; i < x.result; i++) {
      float sum = 0;
      for (unsigned c = 0; c < s.channels; c++) sum += get_sample(&s, raw + i * frame + c * s.bytes);
      in[i] = sum / s.channels;
    }
    int made = resample(in, x.result, out);
    for (int i = 0; i < made; i += 320) {
      int n = made - i < 320 ? made - i : 320;
      for (int k = 0; k < n; k++) {
        long v = lrintf(out[i + k] * 32768.0f);
        v = v > 32767 ? 32767 : v < -32768 ? -32768 : v;
        pcm[2 * k] = v >> 8 & 255;
        pcm[2 * k + 1] = v & 255;
      }
      tell('S', pcm, 2 * n);
    }
  }
}

static void message(const uint8_t *m, size_t len) {
  if (len == 0) return;
  switch (m[0]) {
    case 'C': close_now();
    case 'F': finishing = 1; break;
    case 'P':
      if (s.capture || finishing || queue_len + len - 1 > sizeof queue || (len - 1) % 2) failed(EPROTO);
      memcpy(queue + queue_len, m + 1, len - 1);
      queue_len += len - 1;
      break;
    default: failed(EPROTO);
  }
}

static void listen_in(void) {
  ssize_t n = read(0, inbuf + inlen, sizeof inbuf - inlen);
  if (n < 0 && (errno == EAGAIN || errno == EINTR)) return;
  if (n <= 0) {
    // beam.smp, or the process that held this one, is gone.
    ioctl(s.fd, SNDRV_PCM_IOCTL_DROP);
    _exit(0);
  }
  inlen += n;
  size_t at = 0;
  while (inlen - at >= 2) {
    size_t len = inbuf[at] << 8 | inbuf[at + 1];
    if (inlen - at - 2 < len) break;
    message(inbuf + at + 2, len);
    at += 2 + len;
  }
  memmove(inbuf, inbuf + at, inlen - at);
  inlen -= at;
}

static int use(int capture, char **arg) {
  char path[64];
  int card = atoi(arg[0]), devno = atoi(arg[1]);
  s.capture = capture;
  app_rate = atoi(arg[3]);
  if (app_rate < 8000 || app_rate > 48000) return 2;

  // Not to wait for another user of the device, and never to wait in a read
  // or a write: a stop must be heard at once.
  snprintf(path, sizeof path, "/dev/snd/pcmC%dD%d%c", card, devno, capture ? 'c' : 'p');
  s.fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
  if (s.fd < 0) failed(errno);
  struct stat st;
  // Another device may have come to the same place.
  if (fstat(s.fd, &st) || st.st_ino != strtoull(arg[2], NULL, 10)) failed(ENODEV);
  snprintf(path, sizeof path, "/dev/snd/controlC%d", card);
  int ctl = open(path, O_RDWR | O_CLOEXEC);

  // The model may be using every CPU.
  struct sched_param sp = {.sched_priority = 10};
  sched_setscheduler(0, SCHED_FIFO, &sp);
  give_up_privileges(1);

  if (ctl >= 0) {
    open_mixer(ctl, capture);
    close(ctl);
  }
  int err = choose(&s, app_rate);
  if (err) failed(err);
  if (capture) resample_to(s.rate, app_rate);
  else resample_to(app_rate, s.rate);
  if (capture && ioctl(s.fd, SNDRV_PCM_IOCTL_START)) failed(errno);
  tell('O', NULL, 0);

  for (;;) {
    int wait = -1;
    struct pollfd p[3] = {{0, POLLIN, 0}, {-1, 0, 0}, {outlen ? 1 : -1, POLLOUT, 0}};
    if (capture) p[1] = (struct pollfd){s.fd, POLLIN, 0};
    else if (draining) wait = 2;
    else if (dev_at < dev_len || queue_len) p[1] = (struct pollfd){s.fd, POLLOUT, 0};
    else if (out_frames && idle_since) wait = 30;

    int n = poll(p, 3, wait);
    if (n < 0 && errno != EINTR) failed(errno);
    // First: this may be the stop.
    if (n > 0 && p[0].revents) listen_in();
    if (n > 0 && p[2].revents) flush_out();
    if (capture) {
      if (n > 0 && p[1].revents) record();
      continue;
    }
    if (n == 0 && !draining && idle_since) {
      // A short sound that nothing follows: it does not wait for more.
      ioctl(s.fd, SNDRV_PCM_IOCTL_START);
      idle_since = 0;
    }
    heard_ms();
    if (!draining) play();
    if (draining == 1 && drained()) {
      draining = 2;
      tell_u32('Q', in_samples * 1000 / app_rate);
      // The other side closes. Until then there is nothing to do.
      struct pollfd last = {0, POLLIN, 0};
      for (;;) {
        poll(&last, 1, -1);
        listen_in();
      }
    }
  }
}

// Only a process that runs this very program.
static int kill_one(int pid) {
  char path[64];
  struct stat mine, its;
  snprintf(path, sizeof path, "/proc/%d/exe", pid);
  if (pid <= 1 || stat("/proc/self/exe", &mine) || stat(path, &its) || mine.st_ino != its.st_ino ||
      mine.st_dev != its.st_dev)
    return 1;
  return kill(pid, SIGKILL) != 0;
}

int main(int argc, char **argv) {
  // 0, 1 and 2 are taken, so that no device gets one of them.
  int fd;
  while ((fd = open("/dev/null", O_RDWR | O_CLOEXEC)) >= 0 && fd < 3) {}
  if (fd > 2) close(fd);
  signal(SIGPIPE, SIG_IGN);
  fcntl(1, F_SETFL, fcntl(1, F_GETFL) | O_NONBLOCK);
  if (argc == 2 && !strcmp(argv[1], "watch")) return watch();
  if (argc == 3 && !strcmp(argv[1], "kill")) return kill_one(atoi(argv[2]));
  if (argc == 6 && !strcmp(argv[1], "record")) return use(1, argv + 2);
  if (argc == 6 && !strcmp(argv[1], "play")) return use(0, argv + 2);
  fprintf(stderr, "usage: llmos_sound watch | record|play CARD DEV INODE RATE | kill PID\n");
  return 2;
}
