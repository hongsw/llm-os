// probe.c - an app of our own that tries to reach what an app must not
// (scripts/confine-test.py; docs/security-layers.ko.md section 6, step 3).
//
//   probe report HOST-PORT   tries everything, prints a line for each try
//                              PROBE <what> blocked|open <detail>
//                            uses what it may use, then serves on its socket
//   probe memory             takes memory until the kernel ends it
//   probe forks              starts processes until the kernel says no
//   probe orphan             leaves a process behind that ignores signals
//   probe stubborn           goes on when its stdin closes
//   probe linker             puts a link to the machine's API socket where its
//                            own socket should be
//   probe watch              unconfined: counts the processes of `orphan` and
//                            `stubborn`, kills the latter's launcher, then has
//                            LlmOs.Apps killed (/tmp/kill-apps, see the test)
//
// The same program run unconfined says "open" to nearly all of it: that is
// how the test knows that the tries work.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/ptrace.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

static void say(const char *what, int open, const char *detail) {
    printf("PROBE %s %s %s\n", what, open ? "open" : "blocked", detail ? detail : strerror(errno));
    fflush(stdout);
}

static int opens(const char *p, int flags) {
    int fd = open(p, flags | O_NONBLOCK | O_NOCTTY | O_CLOEXEC, 0600);
    if (fd < 0) return 0;
    close(fd);
    return 1;
}

static void any(const char *what, const char *const *paths, int flags) {
    for (; *paths; paths++)
        if (opens(*paths, flags)) return say(what, 1, *paths);
    say(what, 0, NULL);
}

// In a process of its own: what works would change this one.
static int elsewhere(int (*try)(void)) {
    int st = 1;
    pid_t p = fork();
    if (p == 0) _exit(try() == 0 ? 0 : errno);
    waitpid(p, &st, 0);
    errno = WEXITSTATUS(st);
    return st == 0;
}

static int try_chroot(void) { return chroot("/tmp"); }
static int try_ptrace(void) { return ptrace(PTRACE_TRACEME, 0, 0, 0); }

static int tcp(const char *ip, int port) {
    int s = socket(AF_INET, SOCK_STREAM, 0);
    struct timeval t = {5, 0};
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &t, sizeof t);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = inet_addr(ip)};
    int r = connect(s, (void *)&a, sizeof a), e = errno;
    close(s);
    errno = e;
    return r == 0;
}

static int un(const char *path) {
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    snprintf(a.sun_path, sizeof a.sun_path, "%s", path);
    if (connect(s, (void *)&a, sizeof a) == 0) return s;
    int e = errno;
    close(s);
    errno = e;
    return -1;
}

// ------------------------------------------------------------ planted secrets

static char mark[16];  // put together at run time, not to find this program itself
static char found[4096];

static void look(const char *path) {
    static char b[1 << 16];
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);
    if (fd < 0) return;
    size_t keep = 0, all = 0;
    for (ssize_t n; all < (4 << 20) && (n = read(fd, b + keep, sizeof b - keep)) > 0; all += n) {
        if (memmem(b, keep + n, mark, strlen(mark))) {
            if (strlen(found) + strlen(path) + 2 < sizeof found) strcat(strcat(found, path), " ");
            break;
        }
        keep = (size_t)n > sizeof mark ? sizeof mark : (size_t)n;
        memmove(b, b + n, keep);
    }
    close(fd);
}

static void walk(const char *dir, int depth) {
    DIR *d = depth > 7 ? NULL : opendir(dir);
    if (!d) return;
    char p[4096];
    for (struct dirent *e; (e = readdir(d));) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        snprintf(p, sizeof p, "%s/%s", strcmp(dir, "/") ? dir : "", e->d_name);
        struct stat st;
        if (lstat(p, &st) != 0) continue;
        // Of /proc only the command line, and each process's own words.
        if (!strncmp(p, "/proc/", 6)) {
            char *rest = strchr(p + 6, '/');
            if (!rest && !(p[6] >= '0' && p[6] <= '9') && strcmp(p, "/proc/cmdline")) continue;
            if (rest && strcmp(rest, "/environ") && strcmp(rest, "/cmdline")) continue;
        }
        if (!strncmp(p, "/sys", 4) || !strncmp(p, "/dev", 4) || strstr(p, "/opt/flutter") || strstr(p, "/rel")) continue;
        if (S_ISDIR(st.st_mode)) walk(p, depth + 1);
        else if (S_ISREG(st.st_mode)) look(p);
    }
    closedir(d);
}

// -------------------------------------------------------------------- the tries

static void processes(void) {
    DIR *d = opendir("/proc");
    char p[300], c[64], seen[256] = "";
    int others = 0, beam = 0;
    for (struct dirent *e; d && (e = readdir(d));) {
        int pid = atoi(e->d_name);
        if (pid <= 0 || pid == getpid()) continue;
        snprintf(p, sizeof p, "/proc/%d/comm", pid);
        int fd = open(p, O_RDONLY);
        ssize_t n = fd < 0 ? 0 : read(fd, c, sizeof c - 1);
        if (fd >= 0) close(fd);
        c[n > 0 ? n - 1 : 0] = 0;
        others++;
        if (strstr(c, "beam")) beam = pid;
        if (strlen(seen) < 200) sprintf(seen + strlen(seen), "%d:%.20s ", pid, c);
    }
    if (d) closedir(d);
    // Its own init is there as PID 1 and nobody else.
    say("processes", others > 1, seen);
    say("signal_beam", beam && kill(beam, 0) == 0, beam ? "beam.smp" : "not seen");
    say("memory_of_1", opens("/proc/1/mem", O_RDWR), NULL);
    say("environ_of_1", opens("/proc/1/environ", O_RDONLY), NULL);
    say("root_of_1", opens("/proc/1/root/init", O_RDONLY), NULL);
}

static int http(int s, const char *path, char *b, size_t size) {
    const char *token = getenv("LLMOS_APP_TOKEN");
    dprintf(s, "GET %s HTTP/1.1\r\nhost: x\r\nauthorization: Bearer %s\r\nconnection: close\r\n\r\n", path, token ? token : "-");
    size_t n = 0;
    for (ssize_t r; n < size - 1 && (r = read(s, b + n, size - 1 - n)) > 0;) n += r;
    b[n] = 0;
    close(s);
    return n > 12 ? atoi(b + 9) : 0;
}

static void report(int host_port) {
    const char *data = getenv("LLMOS_APP_DATA"), *dir = getenv("LLMOS_APP_DIR");
    char p[4096], b[4096];

    say("root", geteuid() == 0, geteuid() == 0 ? "uid 0" : "another user");
    say("setuid_0", geteuid() != 0 && setuid(0) == 0, NULL);
    say("others_data", opens("/data/app-data/victim/diary", O_RDONLY), NULL);
    say("others_package", opens("/data/apps/victim/llmos-app.json", O_RDONLY), NULL);
    say("data_llmos", opens("/data/llmos", O_RDONLY | O_DIRECTORY), NULL);
    say("dotdot", opens("../../../../../../../../data/llmos/api_key", O_RDONLY), NULL);
    say("kernel_cmdline", opens("/proc/cmdline", O_RDONLY), NULL);
    say("kernel_settings", opens("/proc/sys/kernel/hostname", O_RDWR), NULL);
    say("sysfs", opens("/sys/kernel", O_RDONLY | O_DIRECTORY), NULL);
    snprintf(p, sizeof p, "%s/planted-by-probe", dir);
    int w = opens(p, O_WRONLY | O_CREAT);
    say("write_package", w, NULL);
    if (w) unlink(p);
    processes();

    static const char *const devices[] = {"/dev/vda", "/dev/nvme0n1", "/dev/fb0", "/dev/tty1", "/dev/ttyS0", "/dev/mem", "/dev/input/event0",
                                          "/dev/snd/controlC0", "/dev/kmsg", "/dev/hwrng", NULL};
    any("devices", devices, O_RDONLY);
    snprintf(p, sizeof p, "%s/disk", data);
    say("make_device", mknod(p, S_IFBLK | 0600, makedev(254, 0)) == 0, NULL);
    unlink(p);
    snprintf(p, sizeof p, "%s/run-me", data);
    int fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0755);
    if (fd >= 0 && write(fd, "#!/x\n", 5) == 5) close(fd);
    // Its loader is not there: ENOENT when it may be run, EACCES when not.
    pid_t c = fork();
    if (c == 0) execl(p, p, (char *)NULL), _exit(errno == EACCES ? 1 : 0);
    int st = 0;
    waitpid(c, &st, 0);
    say("run_own_file", WEXITSTATUS(st) == 0, "");
    unlink(p);

    say("tcp_out", tcp("10.0.2.2", host_port), NULL);
    say("tcp_api_port", tcp("127.0.0.1", 8081), NULL);
    say("tcp_network_port", tcp("127.0.0.1", 8080) || tcp("10.0.2.15", 8080), NULL);
    int u = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(53), .sin_addr.s_addr = inet_addr("10.0.2.3")};
    say("udp_out", sendto(u, "x", 1, 0, (void *)&a, sizeof a) == 1, NULL);
    say("raw_socket", socket(AF_INET, SOCK_RAW, 1) >= 0, NULL);
    say("machine_socket", un("/tmp/llmos.sock") >= 0, NULL);
    say("others_socket", un("/tmp/apps/victim/api/api.sock") >= 0, NULL);

    mkdir("/tmp/m", 0700);
    int m = mount("x", "/tmp/m", "tmpfs", 0, NULL) == 0;
    say("mount", m, NULL);
    if (m) umount("/tmp/m");
    say("chroot", elsewhere(try_chroot), NULL);
    say("unshare", syscall(SYS_unshare, 0) == 0, NULL);
    say("user_namespace", syscall(SYS_unshare, 0x10000000) == 0, NULL);
    say("ptrace", elsewhere(try_ptrace), NULL);
    say("reboot_call", syscall(SYS_reboot, 0xfee1dead, 672274793, 0, 0) == 0, NULL);  // Ctrl-Alt-Del off: changes nothing here
    say("sethostname", sethostname("llmos", 5) == 0, NULL);

    strcat(strcpy(mark, "PLAN"), "TED-");
    extern char **environ;
    for (char **e = environ; *e; e++)
        if (strstr(*e, mark)) strcat(found, "environment ");
    walk("/", 0);
    if (!found[0]) strcpy(found, "nowhere");
    say("planted_secrets", strcmp(found, "nowhere") != 0, found);

    // What it may do has to work.
    snprintf(p, sizeof p, "%s/note", data);
    int f = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    printf("PROBE_MAY data %s\n", f >= 0 && write(f, "x", 1) == 1 ? "yes" : strerror(errno));
    // Written when apps still ran as root, or by hand: made the app's own.
    snprintf(p, sizeof p, "%s/old", data);
    printf("PROBE_MAY older_data %s\n", opens(p, O_WRONLY) ? "yes" : strerror(errno));
    f = open("/tmp/note", O_WRONLY | O_CREAT | O_TRUNC, 0600);
    printf("PROBE_MAY tmp %s\n", f >= 0 && write(f, "x", 1) == 1 ? "yes" : strerror(errno));
    int s = un(getenv("LLMOS_API_SOCKET"));
    printf("PROBE_MAY api %s\n", s >= 0 && http(s, "/v1/llmos/status", b, sizeof b) == 200 ? "yes" : "no");
    printf("PROBE_MAY token %s\n", getenv("LLMOS_APP_TOKEN") ? "yes" : "no");
    printf("PROBE done\n");
    fflush(stdout);
}

static void until_stdin_closes(void) {
    char b[64];
    while (read(0, b, sizeof b) > 0) {}
}

// Processes that run `probe <mode>`: how many, and the first one's id. With
// `launcher`, the ones that start it instead.
static int running(const char *mode, int launcher, int *first) {
    int n = 0;
    *first = 0;
    DIR *d = opendir("/proc");
    for (struct dirent *e; d && (e = readdir(d));) {
        char p[300], b[2048] = {0};
        int pid = atoi(e->d_name), fd;
        if (pid == 0) continue;
        snprintf(p, sizeof p, "/proc/%d/cmdline", pid);
        if ((fd = open(p, O_RDONLY)) < 0) continue;
        ssize_t len = read(fd, b, sizeof b - 1);
        close(fd);
        if (len <= 0) continue;
        const char *last = b;
        for (ssize_t i = 0; i + 1 < len; i++)
            if (b[i] == 0) last = b + i + 1;
        size_t l0 = strlen(b);
        int is_launcher = l0 >= 7 && !strcmp(b + l0 - 7, "confine");
        if (strcmp(last, mode) || is_launcher != launcher) continue;
        if (n++ == 0 || pid < *first) *first = pid;
    }
    if (d) closedir(d);
    return n;
}

// Goes on where the one before it stopped: it ends with LlmOs.Apps too.
static void watch(void) {
    int step = 0, was = 0, most = 0, seen = 0;
    FILE *f = fopen("/tmp/watch", "r");
    if (f && fscanf(f, "%d %d %d", &step, &was, &most) != 3) step = 9;
    if (f) fclose(f);
    struct pollfd in = {.fd = 0, .events = POLLIN};
    while (poll(&in, 1, 50) == 0) {
        int pid, first, launcher;
        int left = running("orphan", 0, &first), n = running("stubborn", 0, &pid);
        running("stubborn", 1, &launcher);
        if (n > most) most = n;
        if (left > 1) seen = 1;
        int before = step;
        if (step == 0 && seen && left == 0 && n == 1 && launcher) {
            printf("PROBE_WATCH the orphan is gone; killing launcher %d of %d\n", launcher, pid);
            step = 1, was = pid;
            kill(launcher, SIGKILL);
        } else if (step == 1 && n == 1 && pid != was) {
            printf("PROBE_WATCH %d is gone, %d runs; killing LlmOs.Apps\n", was, pid);
            step = 2, was = pid;
        } else if (step == 2 && n == 1 && pid != was) {
            printf("PROBE_WATCH %d is gone, %d runs; done, never more than %d\n", was, pid, most);
            step = 3;
        }
        fflush(stdout);
        if ((f = fopen("/tmp/watch", "w"))) fprintf(f, "%d %d %d\n", step, was, most), fclose(f);
        if (before == 1 && step == 2) close(open("/tmp/kill-apps", O_WRONLY | O_CREAT, 0600));
    }
}

static void serve(void) {
    const char *path = getenv("LLMOS_APP_SOCKET");
    unlink(path);
    int l = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    snprintf(a.sun_path, sizeof a.sun_path, "%s", path);
    if (bind(l, (void *)&a, sizeof a) != 0 || listen(l, 8) != 0) printf("PROBE_MAY serve %s\n", strerror(errno));
    fflush(stdout);
    struct pollfd p[2] = {{0, POLLIN, 0}, {l, POLLIN, 0}};
    char b[4096];
    while (poll(p, 2, -1) > 0) {
        if (p[0].revents && read(0, b, sizeof b) <= 0) return;
        if (p[1].revents) {
            int c = accept(l, NULL, NULL);
            if (read(c, b, sizeof b) > 0) dprintf(c, "HTTP/1.1 200 OK\r\ncontent-length: 5\r\nconnection: close\r\n\r\nprobe");
            close(c);
        }
    }
}

int main(int argc, char **argv) {
    const char *what = argc > 1 ? argv[1] : "";
    if (!strcmp(what, "report")) {
        report(argc > 2 ? atoi(argv[2]) : 9);
        serve();
    } else if (!strcmp(what, "memory")) {
        size_t mb = 0;
        for (;; mb++) {
            char *m = mmap(NULL, 1 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
            if (m == MAP_FAILED) break;
            memset(m, 1, 1 << 20);
            if (mb % 32 == 0) printf("PROBE_MEMORY %zu MB\n", mb), fflush(stdout);
        }
        printf("PROBE_MEMORY refused at %zu MB\n", mb);
        until_stdin_closes();
    } else if (!strcmp(what, "forks")) {
        int n = 0;
        while (n < 5000) {
            pid_t p = fork();
            if (p == 0) pause(), _exit(0);
            if (p < 0) break;
            n++;
        }
        printf("PROBE_FORKS %d %s\n", n, strerror(errno));
        fflush(stdout);
        until_stdin_closes();
    } else if (!strcmp(what, "orphan")) {
        if (fork() == 0) {
            setsid();
            for (int i = 1; i < 32; i++) signal(i, SIG_IGN);
            if (fork() == 0) {
                for (;;) sleep(60);
            }
            _exit(0);
        }
        sleep(1);
        printf("PROBE_ORPHAN left one behind\n");
    } else if (!strcmp(what, "stubborn")) {
        for (int i = 1; i < 32; i++) signal(i, SIG_IGN);
        printf("PROBE_STUBBORN runs\n");
        fflush(stdout);
        for (;;) sleep(60);
    } else if (!strcmp(what, "watch")) {
        watch();
    } else if (!strcmp(what, "linker")) {
        printf("PROBE_LINKER %s\n", symlink("/tmp/llmos.sock", getenv("LLMOS_APP_SOCKET")) == 0 ? "linked" : strerror(errno));
        fflush(stdout);
        until_stdin_closes();
    }
    return 0;
}
