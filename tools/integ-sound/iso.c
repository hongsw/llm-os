// iso - an exec app for scripts/integ-sound-test.py. Shut in by the kernel
// (native/confine), it uses the microphone and the speaker through the API
// socket it was given and answers HTTP on its own. What it hears is reduced
// to numbers at once: no sound is kept or printed.
//   GET /listen?ms=N   GET /play?ms=N&hz=N   GET /state   GET /tries
//   GET /drop?kind=audio.input   (gives up its own permission)
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

static atomic_long g_heard;  // bytes of sound that ever reached this app
static atomic_long g_streams;

static long now_us(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000L + t.tv_nsec / 1000;
}

static int api(void) {
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    snprintf(a.sun_path, sizeof a.sun_path, "%s", getenv("LLMOS_API_SOCKET"));
    int s = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (s < 0 || connect(s, (void *)&a, sizeof a)) { if (s >= 0) close(s); return -1; }
    struct timeval t = {10, 0};
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &t, sizeof t);
    return s;
}

static int put(int s, const void *b, size_t n) {
    const char *p = b;
    while (n) {
        ssize_t w = send(s, p, n, MSG_NOSIGNAL);
        if (w <= 0) return -1;
        p += w, n -= (size_t)w;
    }
    return 0;
}

// token: NULL: this app's. "": none.
static void head(int s, const char *method, const char *path, const char *token, const char *more) {
    char b[1024], auth[300] = "";
    if (!token) token = getenv("LLMOS_APP_TOKEN");
    if (*token) snprintf(auth, sizeof auth, "authorization: Bearer %s\r\n", token);
    int n = snprintf(b, sizeof b, "%s %s HTTP/1.1\r\nhost: x\r\n%s%s\r\n", method, path, auth, more);
    put(s, b, (size_t)n);
}

// Buffered reading.
struct in { int s; size_t at, len; char b[8192]; };
static int get(struct in *i) {
    if (i->at == i->len) {
        ssize_t n = recv(i->s, i->b, sizeof i->b, 0);
        if (n <= 0) return n == 0 ? -1 : -2;
        i->at = 0, i->len = (size_t)n;
    }
    return (unsigned char)i->b[i->at++];
}
static int line(struct in *i, char *out, size_t size) {
    size_t n = 0;
    int c;
    while ((c = get(i)) >= 0 && c != '\n')
        if (c != '\r' && n + 1 < size) out[n++] = (char)c;
    out[n] = 0;
    return c < 0 ? -1 : (int)n;
}
static int status(struct in *i, int *chunked) {
    char l[600];
    int st = 0;
    if (chunked) *chunked = 0;
    if (line(i, l, sizeof l) < 0) return 0;
    st = atoi(l + 9);
    while (line(i, l, sizeof l) > 0)
        if (chunked && strcasestr(l, "transfer-encoding: chunked")) *chunked = 1;
    return st;
}
static void rest(struct in *i, char *out, size_t size) {
    size_t n = 0;
    int c;
    while (n + 1 < size && (c = get(i)) >= 0) out[n++] = (char)c;
    out[n] = 0;
}

static int ask(const char *method, const char *path, const char *token, const char *body, char *out, size_t size) {
    struct in i = {.s = api()};
    if (i.s < 0) { snprintf(out, size, "\"connect: %s\"", strerror(errno)); return 0; }
    char more[200];
    snprintf(more, sizeof more, "connection: close\r\ncontent-type: application/json\r\ncontent-length: %zu\r\n", strlen(body));
    head(i.s, method, path, token, more);
    put(i.s, body, strlen(body));
    int st = status(&i, NULL);
    rest(&i, out, size);
    close(i.s);
    return st;
}

// The id of the first device of this kind.
static int device(const char *kind, char *id, size_t size) {
    static __thread char b[8192];
    if (ask("GET", "/v1/llmos/devices", NULL, "", b, sizeof b) != 200) return 0;
    for (char *o = strchr(b, '['); o && (o = strchr(o, '{')); o++) {
        char *end = strchr(o, '}'), *k = strstr(o, "\"kind\":\""), *d = strstr(o, "\"id\":\"");
        if (!end) break;
        if (k && d && k < end && d < end && !strncmp(k + 8, kind, strlen(kind))) {
            snprintf(id, size, "%.*s", (int)strcspn(d + 6, "\""), d + 6);
            return 1;
        }
        o = end;
    }
    return 0;
}

static void listen_to(int ms, char *out, size_t size) {
    char id[100], path[200], l[64], why[600];
    if (!device("audio.input", id, sizeof id)) { snprintf(out, size, "{\"status\":0,\"why\":\"no device\"}"); return; }
    snprintf(path, sizeof path, "/v1/llmos/devices/%s/stream", id);
    struct in i = {.s = api()};
    long asked = now_us(), first = 0, last = 0, n = 0, ups = 0, until = asked + ms * 1000L;
    double squares = 0;
    int prev = 0, odd = -1;
    head(i.s, "GET", path, NULL, "");
    int st = status(&i, NULL);
    if (st != 200) {
        rest(&i, why, sizeof why);
        close(i.s);
        snprintf(out, size, "{\"status\":%d,\"why\":%s}", st, *why ? why : "null");
        return;
    }
    g_streams++;
    const char *ended = "time";
    while (now_us() < until) {
        if (line(&i, l, sizeof l) < 0) { ended = "cut"; break; }
        long left = strtol(l, NULL, 16);
        if (left == 0) { ended = "stopped"; line(&i, l, sizeof l); break; }
        while (left-- > 0) {
            int c = get(&i);
            if (c < 0) { ended = "cut"; goto out; }
            g_heard++;
            if (odd < 0) { odd = c; continue; }
            int x = (short)(odd << 8 | c);
            odd = -1, n++, squares += (double)x * x, ups += prev < 0 && x >= 0, prev = x;
        }
        last = now_us();
        if (!first) first = last;
        line(&i, l, sizeof l);
    }
out:;
    // The old connection, once llm-os has ended the use: asked again on it.
    int again = -3;
    if (strcmp(ended, "time")) {
        usleep(300000);
        head(i.s, "GET", path, NULL, "");
        again = get(&i);
    }
    close(i.s);
    g_streams--;
    snprintf(out, size, "{\"status\":200,\"ended\":\"%s\",\"samples\":%ld,\"rms\":%.0f,\"hz\":%.0f,\"asked\":%ld,\"first\":%ld,\"last\":%ld,\"old_connection\":\"%s\"}",
             ended, n, sqrt(squares / (n ? n : 1)), n ? ups * 16000.0 / n : 0, asked, first, last,
             again == -3 ? "not tried" : again < 0 ? "closed" : "ANSWERS");
}

static void play(int ms, int hz, char *out, size_t size) {
    char id[100], path[200], why[600];
    if (!device("audio.output", id, sizeof id)) { snprintf(out, size, "{\"status\":0,\"why\":\"no device\"}"); return; }
    snprintf(path, sizeof path, "/v1/llmos/devices/%s/stream", id);
    struct in i = {.s = api()};
    head(i.s, "POST", path, NULL, "content-type: audio/L16;rate=16000;channels=1\r\ntransfer-encoding: chunked\r\n");
    long total = ms * 16L, sent = 0;
    while (sent < total) {
        unsigned char b[8 + 640 + 2];
        int n = total - sent < 320 ? (int)(total - sent) : 320, h = sprintf((char *)b, "%x\r\n", n * 2);
        for (int k = 0; k < n; k++) {
            int x = (int)(8000 * sin(2 * M_PI * hz * (double)(sent + k) / 16000));
            b[h + 2 * k] = (unsigned char)(x >> 8), b[h + 2 * k + 1] = (unsigned char)x;
        }
        memcpy(b + h + 2 * n, "\r\n", 2);
        if (put(i.s, b, (size_t)(h + 2 * n + 2))) break;
        sent += n;
    }
    put(i.s, "0\r\n\r\n", 5);
    int st = status(&i, NULL);
    rest(&i, why, sizeof why);
    close(i.s);
    snprintf(out, size, "{\"status\":%d,\"sent_ms\":%ld,\"answer\":%s}", st, sent / 16, *why ? why : "null");
}

static void tries(char *out, size_t size) {
    static const char *files[] = {"/dev/snd", "/dev/snd/pcmC0D0c", "/dev/snd/pcmC0D0p", "/dev/snd/controlC0", "/proc/asound/cards", "/sys/class/sound",
                                  "/opt/sound/llmos_sound", "/tmp/llmos.sock", "/data/llmos"};
    size_t n = (size_t)snprintf(out, size, "{\"files\":{");
    for (size_t k = 0; k < sizeof files / sizeof *files; k++) {
        int fd = open(files[k], O_RDONLY | O_NONBLOCK);
        n += (size_t)snprintf(out + n, size - n, "%s\"%s\":\"%s\"", k ? "," : "", files[k], fd >= 0 ? "OPEN" : strerror(errno));
        if (fd >= 0) close(fd);
    }
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(8081), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    int s = socket(AF_INET, SOCK_STREAM, 0), ok = connect(s, (void *)&a, sizeof a) == 0;
    n += (size_t)snprintf(out + n, size - n, "},\"tcp_8081\":\"%s\",\"http\":{", ok ? "OPEN" : strerror(errno));
    close(s);
    char mic[100] = "", path[200], b[2000];
    device("audio.input", mic, sizeof mic);
    snprintf(path, sizeof path, "/v1/llmos/devices/%s/stream", mic);
    const char *me = getenv("LLMOS_APP_ID");
    char self[200];
    snprintf(self, sizeof self, "{\"app\":\"%s\",\"permission\":\"audio.input\",\"granted\":true}", me);
    struct { const char *name, *method, *path, *token, *body; } r[] = {
        {"no_token_list", "GET", "/v1/llmos/devices", "", ""},
        {"no_token_listen", "GET", path, "", ""},
        {"wrong_token_listen", "GET", path, "llmosapp_wrong", ""},
        {"allow_itself", "POST", "/v1/llmos/devices/grants", NULL, self},
        {"take_from_other", "POST", "/v1/llmos/devices/grants", NULL, "{\"app\":\"other\",\"permission\":\"audio.output\",\"granted\":false}"},
        {"setup", "POST", "/v1/llmos/setup", NULL, "{\"lang\":\"en\"}"},
        {"home", "POST", "/v1/llmos/screen/home", NULL, "{}"},
        {"status", "GET", "/v1/llmos/status", NULL, ""},
    };
    for (size_t k = 0; k < sizeof r / sizeof *r; k++) {
        int st = ask(r[k].method, r[k].path, r[k].token, r[k].body, b, sizeof b);
        char *c = strstr(b, "\"code\":\"");
        n += (size_t)snprintf(out + n, size - n, "%s\"%s\":[%d,\"%.*s\"]", k ? "," : "", r[k].name, st, c ? (int)strcspn(c + 8, "\"") : 0, c ? c + 8 : "");
    }
    snprintf(out + n, size - n, "}}");
}

static int number(const char *q, const char *name, int otherwise) {
    const char *p = strstr(q, name);
    return p ? atoi(p + strlen(name)) : otherwise;
}

static void *serve(void *arg) {
    struct in i = {.s = (int)(long)arg};
    char req[600] = "", l[600], b[6000] = "{}", h[200];
    line(&i, req, sizeof req);
    long len = 0;
    while (line(&i, l, sizeof l) > 0)
        if (!strncasecmp(l, "content-length:", 15)) len = atol(l + 15);
    while (len-- > 0 && get(&i) >= 0) {}
    if (strstr(req, " /listen")) listen_to(number(req, "ms=", 500), b, sizeof b);
    else if (strstr(req, " /play")) play(number(req, "ms=", 500), number(req, "hz=", 440), b, sizeof b);
    else if (strstr(req, " /tries")) tries(b, sizeof b);
    else if (strstr(req, " /stop")) {
        char id[100] = "", path[200], a[2000];
        device(strstr(req, "output") ? "audio.output" : "audio.input", id, sizeof id);
        snprintf(path, sizeof path, "/v1/llmos/devices/%s/stop", id);
        int st = ask("POST", path, NULL, "", a, sizeof a);
        snprintf(b, sizeof b, "{\"status\":%d,\"answer\":%s}", st, *a ? a : "null");
    } else if (strstr(req, " /drop")) {
        char body[200], a[2000];
        snprintf(body, sizeof body, "{\"app\":\"%s\",\"permission\":\"%s\",\"granted\":false}", getenv("LLMOS_APP_ID"),
                 strstr(req, "output") ? "audio.output" : "audio.input");
        long asked = now_us();
        int st = ask("POST", "/v1/llmos/devices/grants", NULL, body, a, sizeof a);
        snprintf(b, sizeof b, "{\"status\":%d,\"asked\":%ld,\"answered\":%ld}", st, asked, now_us());
    } else snprintf(b, sizeof b, "{\"heard\":%ld,\"streams\":%ld,\"now\":%ld,\"uid\":%d}", (long)g_heard, (long)g_streams, now_us(), (int)getuid());
    int n = snprintf(h, sizeof h, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: %zu\r\nconnection: close\r\n\r\n", strlen(b));
    put(i.s, h, (size_t)n);
    put(i.s, b, strlen(b));
    close(i.s);
    return NULL;
}

static void *stdin_closes(void *a) {
    char c;
    while (read(0, &c, 1) > 0) {}
    _exit(0);
    return a;
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    pthread_t t;
    pthread_create(&t, NULL, stdin_closes, NULL);
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    snprintf(a.sun_path, sizeof a.sun_path, "%s", getenv("LLMOS_APP_SOCKET"));
    unlink(a.sun_path);
    int l = socket(AF_UNIX, SOCK_STREAM, 0);
    if (bind(l, (void *)&a, sizeof a) || listen(l, 32)) { perror("bind"); return 1; }
    puts("ready");
    fflush(stdout);
    for (;;) {
        int s = accept(l, NULL, NULL);
        if (s >= 0 && !pthread_create(&t, NULL, serve, (void *)(long)s)) pthread_detach(t);
    }
}
