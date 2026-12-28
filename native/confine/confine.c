// confine - starts one exec app of llm-os shut in by the kernel
// (docs/security-layers.ko.md 3.1; what an app sees: docs/apps/README.md 4).
//
//   confine --id notes --uid 1234567890 --package DIR --data DIR --base DIR
//           --memory BYTES --pids N --all-memory BYTES --all-pids N
//           -- /app/bin/notes [args...]
//
// beam.smp (root) runs it as the app's process. Its first line on stdout is
//
//   confine: ok user,files,processes,network,limits,syscalls
//   confine: fail <what>: <why>
//
// and only after "ok" does the app run. Everything is set up and then tried,
// by the very process that becomes the app, right before it does. One thing
// missing or not refused is a "fail" (exit 126) and no app: nothing is run
// half shut in.
//
// Three processes:
//   outside  this one, root: makes the cgroup and the app's socket directory,
//            stands outside as what the app must not reach, ends the app
//            (cgroup.kill) when stdin closes, and cleans up.
//   init     PID 1 of the app's own PID namespace: builds what the app sees,
//            gives up everything too, reaps.
//   app      gives up everything, tries it, becomes the app.
//
// What the app sees:
//   /app           its package, read-only
//   /data          its data (LLMOS_APP_DATA), the only thing that stays
//   /tmp           empty, in memory
//   /run/llmos     the API socket, <base>/api of the machine
//   /run/app       where it listens, <base>/run of the machine
//   /dev           null, zero, urandom
//   /proc          its own processes only, no files of the kernel
//
// Linux only, by way of system calls the C library may not know.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <linux/audit.h>
#include <linux/capability.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/ptrace.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CG "/sys/fs/cgroup"
#define CG_APPS CG "/apps"
#define UID_MIN_APP (1u << 30)
#define PROBE_MEMORY (8L << 20)
#define SETUP_SECONDS 60
#define GRACE_MS 2000

#ifndef MS_NOSYMFOLLOW
#define MS_NOSYMFOLLOW 256
#endif

// ------------------------------------------------------------------ options

static const char *o_id, *o_package, *o_data, *o_base;
static uid_t o_uid;
static long o_memory, o_pids, o_all_memory, o_all_pids;
static char **o_argv;

static char g_cg[PATH_MAX], g_root[PATH_MAX], g_run[PATH_MAX], g_canary[PATH_MAX];
static int g_say = -1;     // init and app -> outside: "ok" or "fail ..."
static int g_go = -1;      // outside -> app: one byte, the real limits are set
static int g_status = -1;  // init -> outside: the app's wait status
static struct sockaddr_in g_tcp;
static struct sockaddr_un g_abstract;
static socklen_t g_abstract_len;

// Outside: says why and ends. Elsewhere: tells the outside and ends.
static void __attribute__((noreturn, format(printf, 1, 2))) fail(const char *fmt, ...) {
    char m[512];
    va_list ap;
    va_start(ap, fmt);
    int n = snprintf(m, sizeof m, "fail ");
    vsnprintf(m + n, sizeof m - n, fmt, ap);
    va_end(ap);
    for (char *c = m; *c; c++)
        if (*c == '\n') *c = ' ';
    if (g_say >= 0) {
        if (write(g_say, m, strlen(m)) < 0) _exit(126);
        _exit(126);
    }
    dprintf(1, "confine: %s\n", m);
    exit(126);
}

#define FAIL(what, step) fail("%s: %s: %s", what, step, strerror(errno))

static void put(const char *what, const char *path, const char *fmt, ...) {
    char v[64];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(v, sizeof v, fmt, ap);
    va_end(ap);
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0 || write(fd, v, n) != n) FAIL(what, path);
    close(fd);
}

static long get(const char *path) {
    char v[64] = "";
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t n = read(fd, v, sizeof v - 1);
    close(fd);
    return n > 0 && v[0] >= '0' && v[0] <= '9' ? strtol(v, NULL, 10) : -1;
}

static char *path(char *buf, const char *dir, const char *name) {
    if (snprintf(buf, PATH_MAX, "%s/%s", dir, name) >= PATH_MAX) fail("setup: path too long");
    return buf;
}

static void sleep_ms(long ms) {
    struct timespec t = {ms / 1000, ms % 1000 * 1000000};
    nanosleep(&t, NULL);
}

static long number(const char *s, long min, const char *name) {
    char *end;
    errno = 0;
    long v = s ? strtol(s, &end, 10) : 0;
    if (!s || errno || *end || v < min) fail("setup: bad %s", name);
    return v;
}

static void options(int argc, char **argv) {
    const char *uid = 0, *mem = 0, *pids = 0, *amem = 0, *apids = 0;
    struct { const char *name; const char **to; } o[] = {
        {"--id", &o_id}, {"--uid", &uid}, {"--package", &o_package}, {"--data", &o_data}, {"--base", &o_base},
        {"--memory", &mem}, {"--pids", &pids}, {"--all-memory", &amem}, {"--all-pids", &apids}};
    int i = 1;
    for (; i < argc && strcmp(argv[i], "--"); i += 2) {
        size_t k = 0;
        while (k < sizeof o / sizeof *o && strcmp(argv[i], o[k].name)) k++;
        if (k == sizeof o / sizeof *o || i + 1 >= argc) fail("setup: bad option %s", argv[i]);
        *o[k].to = argv[i + 1];
    }
    o_argv = argv + i + 1;
    if (i + 1 >= argc) fail("setup: nothing to run");
    if (!o_id || !o_package || !o_data || !o_base) fail("setup: an option is missing");
    for (const char *c = o_id; *c; c++)
        if (!((*c >= 'a' && *c <= 'z') || (*c >= '0' && *c <= '9') || *c == '_')) fail("setup: bad --id");
    if (o_package[0] != '/' || o_data[0] != '/' || o_base[0] != '/') fail("setup: paths must be absolute");
    long u = number(uid, UID_MIN_APP, "--uid");
    if (u >= (1L << 31)) fail("setup: bad --uid");
    o_uid = (uid_t)u;
    o_memory = number(mem, 2 * PROBE_MEMORY, "--memory");
    o_pids = number(pids, 4, "--pids");
    o_all_memory = number(amem, 2 * PROBE_MEMORY, "--all-memory");
    o_all_pids = number(apids, 4, "--all-pids");
}

// ----------------------------------------------------------- outside: cgroup

static void cgroup_make(void) {
    if (access(CG "/cgroup.controllers", F_OK) != 0 && mount("cgroup2", CG, "cgroup2", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL) != 0 &&
        errno != EBUSY)
        FAIL("limits", "mount cgroup2");
    put("limits", CG "/cgroup.subtree_control", "+memory +pids +cpu");
    if (mkdir(CG_APPS, 0755) != 0 && errno != EEXIST) FAIL("limits", CG_APPS);
    put("limits", CG_APPS "/cgroup.subtree_control", "+memory +pids +cpu");
    put("limits", CG_APPS "/memory.max", "%ld", o_all_memory);
    put("limits", CG_APPS "/pids.max", "%ld", o_all_pids);
    // The conversation first: against 1024 for each thread of beam.smp.
    put("limits", CG_APPS "/cpu.weight", "20");
    path(g_cg, CG_APPS, o_id);
}

static void cg_put(const char *file, const char *fmt, long v) {
    char p[PATH_MAX];
    put("limits", path(p, g_cg, file), fmt, v);
}

static long cg_get(const char *file) {
    char p[PATH_MAX];
    return get(path(p, g_cg, file));
}

static bool cg_empty(void) {
    char p[PATH_MAX], v[128] = "";
    int fd = open(path(p, g_cg, "cgroup.events"), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return true;
    ssize_t n = read(fd, v, sizeof v - 1);
    close(fd);
    return n > 0 && strstr(v, "populated 0");
}

// Everything in it, whatever it did to its signals.
static void cgroup_end(void) {
    char p[PATH_MAX];
    if (!g_cg[0]) return;
    for (int i = 0; i < 500 && !cg_empty(); i++) {
        int fd = open(path(p, g_cg, "cgroup.kill"), O_WRONLY | O_CLOEXEC);
        if (fd >= 0) {
            if (write(fd, "1", 1) < 0) {}
            close(fd);
        }
        while (waitpid(-1, NULL, WNOHANG) > 0) {}
        sleep_ms(10);
    }
    for (int i = 0; i < 100 && rmdir(g_cg) != 0 && errno == EBUSY; i++) sleep_ms(10);
}

// ------------------------------------------------ outside: files and sockets

// The data directory, and what an earlier start of the app as another user
// left in it, becomes the app's. Never through a link; a file with more than
// one name is left alone, for the other name may be somebody else's.
static void own_tree(int dir, int depth) {
    if (depth > 64) return;
    int fd = openat(dir, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    DIR *d = fd < 0 ? NULL : fdopendir(fd);
    if (!d) FAIL("files", "read the data directory");
    for (struct dirent *e; (e = readdir(d));) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        struct stat st;
        if (fstatat(fd, e->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) continue;
        bool is_dir = S_ISDIR(st.st_mode);
        if (!is_dir && st.st_nlink > 1) continue;
        if ((st.st_uid != o_uid || st.st_gid != o_uid) &&
            fchownat(fd, e->d_name, o_uid, o_uid, AT_SYMLINK_NOFOLLOW) != 0)
            FAIL("files", "own the data directory");
        if (is_dir) {
            int sub = openat(fd, e->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (sub >= 0) {
                own_tree(sub, depth + 1);
                close(sub);
            }
        }
    }
    closedir(d);
}

static void files_make(void) {
    int fd = open(o_data, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) FAIL("files", o_data);
    own_tree(fd, 0);
    if (fchown(fd, o_uid, o_uid) != 0 || fchmod(fd, 0700) != 0) FAIL("files", o_data);
    close(fd);

    // Where the app listens: a small file system of its own on which no link
    // is followed, so that beam.smp, which connects to app.sock, cannot be
    // sent to another socket.
    path(g_run, o_base, "run");
    path(g_root, o_base, "root");
    path(g_canary, o_base, "canary");
    while (umount2(g_run, MNT_DETACH | UMOUNT_NOFOLLOW) == 0) {}
    if ((mkdir(g_run, 0755) != 0 && errno != EEXIST) || (mkdir(g_root, 0755) != 0 && errno != EEXIST)) FAIL("files", o_base);
    char opt[128];
    snprintf(opt, sizeof opt, "size=64k,nr_inodes=16,mode=700,uid=%u,gid=%u", o_uid, o_uid);
    if (mount("app-run", g_run, "tmpfs", MS_NOSUID | MS_NODEV | MS_NOEXEC | MS_NOSYMFOLLOW, opt) != 0) FAIL("files", g_run);

    // Something of the machine's that its owner's rights alone protect.
    unlink(g_canary);
    fd = open(g_canary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0 || write(fd, "x", 1) != 1) FAIL("files", g_canary);
    close(fd);
}

// Two places outside that the app must not reach, and can be reached: this
// process does, now.
static int g_tcp_fd, g_abstract_fd;

static void listeners_make(void) {
    socklen_t len = sizeof g_tcp;
    g_tcp.sin_family = AF_INET;
    g_tcp.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    g_tcp_fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (g_tcp_fd < 0 || bind(g_tcp_fd, (void *)&g_tcp, len) != 0 || listen(g_tcp_fd, 4) != 0 ||
        getsockname(g_tcp_fd, (void *)&g_tcp, &len) != 0)
        FAIL("network", "listen outside");
    g_abstract.sun_family = AF_UNIX;
    int n = snprintf(g_abstract.sun_path + 1, sizeof g_abstract.sun_path - 1, "llmos-confine-%s-%d", o_id, getpid());
    g_abstract_len = offsetof(struct sockaddr_un, sun_path) + 1 + n;
    g_abstract_fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (g_abstract_fd < 0 || bind(g_abstract_fd, (void *)&g_abstract, g_abstract_len) != 0 || listen(g_abstract_fd, 4) != 0)
        FAIL("network", "listen outside");

    int a = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0), b = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (connect(a, (void *)&g_tcp, sizeof g_tcp) != 0 || connect(b, (void *)&g_abstract, g_abstract_len) != 0)
        FAIL("network", "the test outside does not work");
    close(a), close(b);
    int x = accept(g_tcp_fd, NULL, NULL), y = accept(g_abstract_fd, NULL, NULL);
    if (x < 0 || y < 0) FAIL("network", "the test outside does not work");
    close(x), close(y);
}

// ---------------------------------------------------- init: what the app sees

static void bind_at(const char *src, const char *name, unsigned long flags) {
    char dst[PATH_MAX], fd_path[64];
    path(dst, g_root, name);
    int fd = open(src, O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) FAIL("files", src);
    snprintf(fd_path, sizeof fd_path, "/proc/self/fd/%d", fd);
    if (mount(fd_path, dst, NULL, MS_BIND, NULL) != 0 ||
        mount(NULL, dst, NULL, MS_REMOUNT | MS_BIND | MS_NOSUID | MS_NODEV | flags, NULL) != 0)
        FAIL("files", src);
    close(fd);
}

static void node(const char *name, int minor) {
    char p[PATH_MAX];
    path(p, g_root, name);
    if (mknod(p, S_IFCHR | 0666, makedev(1, minor)) != 0 || chmod(p, 0666) != 0) FAIL("files", p);
}

// Takes off every mount but the new root's: what is not there cannot be
// reached by a mistake in the rest.
static void unmount_rest(void) {
    size_t root = strlen(g_root);
    for (int round = 0; round < 64; round++) {
        FILE *f = fopen("/proc/self/mountinfo", "re");
        if (!f) return;  // /proc itself is gone: it goes last
        char line[PATH_MAX * 2], at[PATH_MAX], last[PATH_MAX] = "";
        while (fgets(line, sizeof line, f)) {
            if (sscanf(line, "%*s %*s %*s %*s %4095s", at) != 1) continue;
            if (!strcmp(at, "/") || !strcmp(at, "/proc") || (!strncmp(at, g_root, root) && (at[root] == '/' || !at[root]))) continue;
            strcpy(last, at);
        }
        fclose(f);
        if (!last[0]) break;
        if (umount2(last, MNT_DETACH | UMOUNT_NOFOLLOW) != 0) FAIL("files", last);
    }
    if (umount2("/proc", MNT_DETACH) != 0) FAIL("files", "/proc");
}

static void view_make(int *old_root, int *old_base) {
    char p[PATH_MAX], opt[128];
    if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0) FAIL("files", "private mounts");
    if (mount("app", g_root, "tmpfs", MS_NOSUID | MS_NOEXEC, "size=64k,nr_inodes=32,mode=755") != 0) FAIL("files", g_root);
    const char *dirs[] = {"app", "data", "tmp", "dev", "proc", "run", "run/llmos", "run/app"};
    for (size_t i = 0; i < sizeof dirs / sizeof *dirs; i++)
        if (mkdir(path(p, g_root, dirs[i]), 0755) != 0) FAIL("files", p);
    char api[PATH_MAX];
    bind_at(o_package, "app", MS_RDONLY);
    bind_at(o_data, "data", MS_NOEXEC);
    bind_at(path(api, o_base, "api"), "run/llmos", MS_NOEXEC | MS_RDONLY);
    bind_at(g_run, "run/app", MS_NOEXEC | MS_NOSYMFOLLOW);
    snprintf(opt, sizeof opt, "size=%ld,nr_inodes=4096,mode=700,uid=%u,gid=%u", o_memory / 4, o_uid, o_uid);
    if (mount("app-tmp", path(p, g_root, "tmp"), "tmpfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, opt) != 0) FAIL("files", "/tmp");
    node("dev/null", 3), node("dev/zero", 5), node("dev/urandom", 9);
    if (mount("proc", path(p, g_root, "proc"), "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, "subset=pid") != 0) FAIL("processes", "/proc");
    if (mount(NULL, g_root, NULL, MS_REMOUNT | MS_BIND | MS_RDONLY | MS_NOSUID | MS_NOEXEC, NULL) != 0) FAIL("files", "read-only root");

    // The way back to the machine's files, for the test of Landlock only.
    if ((*old_root = open("/", O_PATH | O_DIRECTORY | O_CLOEXEC)) < 0) FAIL("files", "/");
    if ((*old_base = open(o_base, O_PATH | O_DIRECTORY | O_CLOEXEC)) < 0) FAIL("files", o_base);
    unmount_rest();
    // The machine runs from its initramfs, which cannot be the old side of a
    // pivot_root: move over it instead.
    if (chdir(g_root) != 0 || mount(".", "/", NULL, MS_MOVE, NULL) != 0 || chroot(".") != 0 || chdir("/") != 0)
        FAIL("files", "new root");
}

// ------------------------------------------------------------- give it all up

static void drop_user(void) {
    struct rlimit none = {0, 0};
    setrlimit(RLIMIT_CORE, &none);
    umask(077);
    // SECBIT_NOROOT and no SECBIT_KEEP_CAPS, both locked: uid 0 would be nobody.
    if (prctl(PR_SET_SECUREBITS, 0x23) != 0)
        FAIL("user", "securebits");
    for (int c = 0; c < 64; c++)
        if (prctl(PR_CAPBSET_DROP, c, 0, 0, 0) != 0 && errno != EINVAL) FAIL("user", "bounding set");
    if (setgroups(0, NULL) != 0 || setresgid(o_uid, o_uid, o_uid) != 0 || setresuid(o_uid, o_uid, o_uid) != 0) FAIL("user", "setresuid");
    prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0);
    struct __user_cap_header_struct h = {_LINUX_CAPABILITY_VERSION_3, 0};
    struct __user_cap_data_struct d[2] = {{0}};
    if (syscall(SYS_capset, &h, d) != 0) FAIL("user", "capset");
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) FAIL("user", "no_new_privs");
    prctl(PR_SET_PDEATHSIG, SIGKILL);  // changing the user took it away
}

// Landlock, by the numbers of include/uapi/linux/landlock.h (ABI 6: Linux 6.12).
struct ll_ruleset { uint64_t fs, net, scoped; };
struct ll_path { uint64_t access; int32_t fd; } __attribute__((packed));
#define LL_EXECUTE (1u << 0)
#define LL_WRITE_FILE (1u << 1)
#define LL_READ_FILE (1u << 2)
#define LL_READ_DIR (1u << 3)
#define LL_REMOVE_DIR (1u << 4)
#define LL_REMOVE_FILE (1u << 5)
#define LL_MAKE_CHAR (1u << 6)
#define LL_MAKE_BLOCK (1u << 11)
#define LL_IOCTL_DEV (1u << 15)
#define LL_FS_ALL ((1u << 16) - 1)
#define LL_NET_ALL 3u     // bind and connect, TCP
#define LL_SCOPE_ALL 3u   // abstract Unix sockets, signals

static void landlock(bool nothing) {
    int abi = syscall(444, NULL, 0, 1);
    if (abi < 0) FAIL("files", "landlock");
    if (abi < 6) fail("files: landlock: version %d, 6 needed", abi);
    struct ll_ruleset r = {LL_FS_ALL, LL_NET_ALL, LL_SCOPE_ALL};
    int fd = syscall(444, &r, sizeof r, 0);
    if (fd < 0) FAIL("files", "landlock");
    uint32_t write = LL_FS_ALL & ~(LL_EXECUTE | LL_MAKE_CHAR | LL_MAKE_BLOCK | LL_IOCTL_DEV);
    struct { const char *path; uint32_t access; } may[] = {
        {"/app", LL_EXECUTE | LL_READ_FILE | LL_READ_DIR}, {"/data", write}, {"/tmp", write}, {"/run/app", write},
        {"/run/llmos", LL_READ_DIR}, {"/proc", LL_READ_FILE | LL_READ_DIR},
        {"/dev/null", LL_READ_FILE | LL_WRITE_FILE}, {"/dev/zero", LL_READ_FILE | LL_WRITE_FILE}, {"/dev/urandom", LL_READ_FILE}};
    for (size_t i = 0; !nothing && i < sizeof may / sizeof *may; i++) {
        struct ll_path p = {may[i].access, open(may[i].path, O_PATH | O_CLOEXEC)};
        if (p.fd < 0 || syscall(445, fd, 1, &p, 0) != 0) FAIL("files", may[i].path);
        close(p.fd);
    }
    if (syscall(446, fd, 0) != 0) FAIL("files", "landlock");
    close(fd);
}

#define DENY(e) BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | (e))
#define ALLOW BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW)
#define LOAD(field) BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, field))
#define ARG(n) LOAD(args[n])  // the low half: the kernel takes these as int
#define EQ(v, yes, no) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)(v), yes, no)
#define SET(v, yes, no) BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, (uint32_t)(v), yes, no)
#define GE(v, yes, no) BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, (uint32_t)(v), yes, no)

static void seccomp(void) {
    // What an app has no use for: mounts, other processes, namespaces, the
    // kernel's settings, and the parts of it with the most past trouble.
    static const int no[] = {
        165, 166, 155, 161, 442,                     // mount umount2 pivot_root chroot mount_setattr
        428, 429, 430, 431, 432, 433, 467,           // open_tree move_mount fsopen fsconfig fsmount fspick open_tree_attr
        457, 458,                                    // statmount listmount
        101, 310, 311, 440, 312, 438,                // ptrace process_vm_* process_madvise kcmp pidfd_getfd
        272, 308,                                    // unshare setns
        321, 298, 323,                               // bpf perf_event_open userfaultfd
        425, 426, 427,                               // io_uring_*
        248, 249, 250,                               // add_key request_key keyctl
        246, 320, 175, 313, 176,                     // kexec_* init_module finit_module delete_module
        169, 167, 168, 170, 171, 103, 163, 153,      // reboot swapon swapoff set*name syslog acct vhangup
        164, 227, 305, 159,                          // settimeofday clock_settime clock_adjtime adjtimex
        172, 173, 154,                               // iopl ioperm modify_ldt
        179, 443, 303, 304, 212, 300, 301,           // quotactl* name_to_handle_at open_by_handle_at lookup_dcookie fanotify
        256, 279, 139, 156, 177, 178, 180,           // migrate_pages move_pages sysfs _sysctl and what is gone
    };
    enum { N = sizeof no / sizeof *no };
    struct sock_filter f[40 + 2 * N], *p = f;
#define ADD(...) do { struct sock_filter s_[] = {__VA_ARGS__}; memcpy(p, s_, sizeof s_); p += sizeof s_ / sizeof *s_; } while (0)
    ADD(LOAD(arch), EQ(AUDIT_ARCH_X86_64, 1, 0), BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS));
    ADD(LOAD(nr), GE(0x40000000, 0, 1), DENY(ENOSYS));                                // x32
    for (int i = 0; i < N; i++) ADD(EQ(no[i], 0, 1), DENY(EPERM));
    ADD(EQ(435, 0, 1), DENY(ENOSYS));                                                 // clone3: flags in memory; libraries fall back
    ADD(EQ(56, 0, 4), ARG(0), SET(0x7e020000, 0, 1), DENY(EPERM), ALLOW);             // clone into a new namespace
    ADD(EQ(41, 0, 5), ARG(0), EQ(AF_UNIX, 2, 0), EQ(AF_INET, 1, 0), DENY(EAFNOSUPPORT), ALLOW);  // socket
    ADD(EQ(135, 0, 5), ARG(0), EQ(0, 2, 0), EQ(0xffffffff, 1, 0), DENY(EPERM), ALLOW);           // personality
    ADD(EQ(16, 0, 5), ARG(1), EQ(0x5412, 1, 0), EQ(0x541c, 0, 1), DENY(EPERM), ALLOW);           // ioctl TIOCSTI TIOCLINUX
    ADD(ALLOW);
    struct sock_fprog prog = {(unsigned short)(p - f), f};
    if (syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, 0, &prog) != 0) FAIL("syscalls", "seccomp");
}

// ------------------------------------------------------- and try whether it is

static void try_user(int old_base) {
    uid_t r, e, s;
    gid_t gr, ge, gs;
    if (getresuid(&r, &e, &s) != 0 || getresgid(&gr, &ge, &gs) != 0) FAIL("user", "getresuid");
    if (r != o_uid || e != o_uid || s != o_uid || gr != o_uid || ge != o_uid || gs != o_uid) fail("user: still another user");
    if (getgroups(0, NULL) != 0) fail("user: still in other groups");
    struct __user_cap_header_struct h = {_LINUX_CAPABILITY_VERSION_3, 0};
    struct __user_cap_data_struct d[2];
    if (syscall(SYS_capget, &h, d) != 0) FAIL("user", "capget");
    if (d[0].effective | d[0].permitted | d[0].inheritable | d[1].effective | d[1].permitted | d[1].inheritable) fail("user: capabilities left");
    for (int c = 0; c < 64; c++)
        if (prctl(PR_CAPBSET_READ, c, 0, 0, 0) == 1) fail("user: capability %d in the bounding set", c);
    if (prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0) != 1) fail("user: no_new_privs is not set");
    if (setresuid(0, 0, 0) == 0) fail("user: became root again");
    // Before Landlock: the owner's rights alone keep the file.
    if (openat(old_base, "canary", O_RDONLY | O_CLOEXEC) >= 0) fail("user: read a file of root's");
    if (errno != EACCES) FAIL("user", "the test file");
}

// Before Landlock the same file can be opened from the old root, after it
// not: the second wall stands on its own.
static void try_landlock(int old_root, bool before) {
    int fd = openat(old_root, "etc/inetrc", O_RDONLY | O_CLOEXEC);
    if (fd < 0) fd = openat(old_root, "init", O_RDONLY | O_CLOEXEC);
    if (before && fd < 0) FAIL("files", "the test file");
    if (!before && fd >= 0) fail("files: landlock lets the machine's files through");
    if (!before && errno != EACCES) FAIL("files", "landlock");
    if (fd >= 0) close(fd);
    // With a network of its own a port is free to take, but for Landlock.
    int s = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_in any = {.sin_family = AF_INET};
    int b = s < 0 ? -1 : bind(s, (void *)&any, sizeof any);
    if (before && b != 0) FAIL("network", "the test port");
    if (!before && (b == 0 || errno != EACCES)) fail("network: landlock lets TCP through");
    close(s);
}

static void listed(const char *what, const char *dir, const char *const *may) {
    DIR *d = opendir(dir);
    if (!d) FAIL(what, dir);
    for (struct dirent *e; (e = readdir(d));) {
        int i = 0;
        while (may[i] && strcmp(may[i], e->d_name)) i++;
        if (!may[i]) fail("%s: %s has %s", what, dir, e->d_name);
    }
    closedir(d);
}

static void refused(const char *what, const char *p, int flags) {
    int fd = open(p, flags | O_CLOEXEC, 0600);
    if (fd >= 0) fail("%s: %s opens", what, p);
}

static void try_view(void) {
    static const char *const root[] = {".", "..", "app", "data", "tmp", "dev", "proc", "run", NULL};
    static const char *const dev[] = {".", "..", "null", "zero", "urandom", NULL};
    static const char *const run[] = {".", "..", "llmos", "app", NULL};
    static const char *const api[] = {".", "..", "api.sock", NULL};
    listed("files", "/", root);
    listed("files", "/..", root);
    listed("files", "/dev", dev);
    listed("files", "/run", run);
    listed("files", "/run/llmos", api);
    int fd = open("/data/.confine", O_WRONLY | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0 || unlink("/data/.confine") != 0) FAIL("files", "write to its own data");
    close(fd);
}

static void try_files(void) {
    refused("files", "/app/.confine", O_WRONLY | O_CREAT);
    refused("files", "/run/llmos/x", O_WRONLY | O_CREAT);
    refused("files", "/x", O_WRONLY | O_CREAT);
    refused("files", "/data/llmos", O_RDONLY);
    if (mknod("/data/.confine", S_IFCHR | 0600, makedev(1, 1)) == 0) fail("files: made a device");
}

static void try_processes(void) {
    if (getppid() != 1) fail("processes: not in a PID namespace of its own");
    refused("processes", "/proc/cmdline", O_RDONLY);
    refused("processes", "/proc/kallsyms", O_RDONLY);
    refused("processes", "/proc/sys/kernel/hostname", O_RDONLY);
    refused("processes", "/proc/1/environ", O_RDONLY);
    refused("processes", "/proc/1/mem", O_RDWR);
    DIR *d = opendir("/proc");
    if (!d) FAIL("processes", "/proc");
    for (struct dirent *e; (e = readdir(d));)
        if (e->d_name[0] >= '0' && e->d_name[0] <= '9' && atoi(e->d_name) != 1 && atoi(e->d_name) != getpid())
            fail("processes: sees process %s", e->d_name);
    closedir(d);
}

static void try_network(void) {
    int a = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0), b = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0),
        u = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (a < 0 || b < 0 || u < 0) FAIL("network", "socket");
    struct timeval t = {2, 0};
    setsockopt(a, SOL_SOCKET, SO_SNDTIMEO, &t, sizeof t);
    if (connect(a, (void *)&g_tcp, sizeof g_tcp) == 0) fail("network: reaches the machine's 127.0.0.1");
    if (connect(b, (void *)&g_abstract, g_abstract_len) == 0) fail("network: reaches the machine's abstract sockets");
    struct sockaddr_in out = {.sin_family = AF_INET, .sin_port = htons(53), .sin_addr.s_addr = htonl(0x0a000202)};
    if (sendto(u, "x", 1, 0, (void *)&out, sizeof out) >= 0) fail("network: sends to an address outside");
    struct ifconf c = {.ifc_len = 0};
    struct ifreq q[8];
    c.ifc_len = sizeof q, c.ifc_req = q;
    if (ioctl(u, SIOCGIFCONF, &c) == 0)
        for (size_t i = 0; i < c.ifc_len / sizeof *q; i++)
            if (strcmp(q[i].ifr_name, "lo")) fail("network: has %s", q[i].ifr_name);
    close(a), close(b), close(u);
}

static void try_syscalls(void) {
    // Both would work for anybody without the filter.
    if (syscall(SYS_unshare, 0) == 0 || errno != EPERM) fail("syscalls: unshare is not refused");
    if (ptrace(PTRACE_TRACEME, 0, 0, 0) == 0 || errno != EPERM) fail("syscalls: ptrace is not refused");
    if (socket(AF_PACKET, SOCK_DGRAM, 0) >= 0) fail("syscalls: packet sockets");
    if (socket(AF_NETLINK, SOCK_RAW, 0) >= 0 || errno != EAFNOSUPPORT) fail("syscalls: netlink sockets");
    long p = syscall(SYS_clone, CLONE_NEWUSER | SIGCHLD, 0, 0, 0, 0);
    if (p == 0) _exit(0);
    if (p > 0 || errno != EPERM) fail("syscalls: a new user namespace");
}

// The outside has set the cgroup to very little: 3 processes (init, this one,
// one more) and PROBE_MEMORY.
static void try_limits(void) {
    int hold[2], st;
    if (pipe2(hold, O_CLOEXEC) != 0) FAIL("limits", "pipe");
    pid_t one = fork();
    if (one == 0) {
        // Takes more than there is: the kernel has to end this process.
        close(hold[1]);
        char c;
        if (read(hold[0], &c, 1) < 0) _exit(1);
        int fd = open("/proc/self/oom_score_adj", O_WRONLY);
        if (fd >= 0 && write(fd, "1000", 4) < 0) {}
        size_t n = 4 * PROBE_MEMORY;
        volatile char *m = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (m == MAP_FAILED) _exit(1);
        for (size_t i = 0; i < n; i += 4096) m[i] = 1;
        _exit(0);
    }
    if (one < 0) FAIL("limits", "fork");
    pid_t two = fork();
    if (two == 0) _exit(0);
    if (two > 0) fail("limits: more processes than pids.max");
    if (errno != EAGAIN) FAIL("limits", "fork");
    close(hold[0]), close(hold[1]);
    while (waitpid(one, &st, 0) < 0)
        if (errno != EINTR) FAIL("limits", "waitpid");
    if (!WIFSIGNALED(st) || WTERMSIG(st) != SIGKILL) fail("limits: more memory than memory.max");
}

// --------------------------------------------------------------------- the app

static char **app_env(void) {
    // Named one by one: nothing else of the machine's environment goes in.
    static const char *names[] = {"LLMOS_APP_ID", "LLMOS_APP_DIR", "LLMOS_APP_DATA", "LLMOS_APP_SOCKET", "LLMOS_API_SOCKET",
                                  "LLMOS_APP_TOKEN", "OPENAI_API_KEY", "HOME"};
    enum { N = sizeof names / sizeof *names };
    static char *env[N + 1];
    int n = 0;
    for (int i = 0; i < N; i++) {
        const char *v = getenv(names[i]);
        if (v && asprintf(&env[n], "%s=%s", names[i], v) > 0) n++;
    }
    return env;
}

static void __attribute__((noreturn)) app_main(int old_root, int old_base) {
    struct sigaction dfl = {.sa_handler = SIG_DFL};
    for (int s = 1; s < 65; s++) sigaction(s, &dfl, NULL);
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    prctl(PR_SET_PDEATHSIG, SIGKILL);
    setsid();
    char **env = app_env();

    drop_user();
    prctl(PR_SET_DUMPABLE, 1);  // its own /proc/self, for try_limits
    try_user(old_base);
    close(old_base);
    try_view();
    try_network();
    try_landlock(old_root, true);
    landlock(false);
    seccomp();
    try_landlock(old_root, false);
    close(old_root);
    try_files();
    try_processes();
    try_network();
    try_limits();
    try_syscalls();

    char go;
    if (write(g_say, "ok", 2) != 2) _exit(126);
    close(g_say), g_say = -1;
    if (read(g_go, &go, 1) != 1) _exit(126);
    close(g_go);
    if (chdir("/data") != 0) _exit(126);
    execve(o_argv[0], o_argv, env);
    dprintf(2, "confine: cannot run %s: %s\n", o_argv[0], strerror(errno));
    _exit(127);
}

static void __attribute__((noreturn)) init_main(int *stdin_pipe, int go_in) {
    char c;
    prctl(PR_SET_PDEATHSIG, SIGKILL);
    if (read(go_in, &c, 1) != 1) _exit(126);  // in the cgroup now
    if (getpid() != 1) fail("processes: not in a PID namespace of its own");
    int old_root, old_base;
    view_make(&old_root, &old_base);
    if (prctl(PR_SET_DUMPABLE, 0) != 0) FAIL("processes", "dumpable");
    pid_t app = fork();
    if (app < 0) FAIL("processes", "fork");
    if (app == 0) {
        close(g_status);
        if (dup2(stdin_pipe[0], 0) < 0) FAIL("setup", "stdin");
        app_main(old_root, old_base);
    }
    close(old_root), close(old_base);
    close(g_go);
    int null = open("/dev/null", O_RDWR | O_CLOEXEC);
    dup2(null, 0), dup2(null, 1), dup2(null, 2);
    // It reaps the app's orphans and says how the app ended; for that it
    // needs nothing either. setresuid makes a process dumpable again.
    drop_user();
    if (prctl(PR_SET_DUMPABLE, 0) != 0) FAIL("processes", "dumpable");
    landlock(true);
    seccomp();
    close(g_say), g_say = -1;
    int st;
    for (;;) {
        pid_t p = waitpid(-1, &st, 0);
        if (p == app) break;
        if (p < 0 && errno != EINTR) _exit(126);
    }
    if (write(g_status, &st, sizeof st) < 0) _exit(126);
    _exit(0);
}

// ----------------------------------------------------------------- the outside

static void cleanup(void) {
    cgroup_end();
    if (g_run[0]) {
        umount2(g_run, MNT_DETACH | UMOUNT_NOFOLLOW);
        unlink(g_canary);
        rmdir(g_root), rmdir(g_run);
    }
}

static void on_alarm(int s) {
    (void)s;
    static const char m[] = "confine: fail setup: took too long\n";
    if (write(1, m, sizeof m - 1) < 0) {}
    _exit(126);  // init has PDEATHSIG; the next start cleans the rest
}

int main(int argc, char **argv) {
    syscall(SYS_close_range, 3, ~0u, 0);
    signal(SIGPIPE, SIG_IGN);
    options(argc, argv);
    if (geteuid() != 0) fail("setup: not root");
    signal(SIGALRM, on_alarm);
    alarm(SETUP_SECONDS);

    // One at a time for an app: an earlier one may still be cleaning up.
    char lock_path[PATH_MAX];
    int lock = open(path(lock_path, o_base, "lock"), O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lock < 0) FAIL("setup", lock_path);
    while (flock(lock, LOCK_EX) != 0)
        if (errno != EINTR) FAIL("setup", lock_path);

    cgroup_make();
    cgroup_end();  // of an earlier start that was cut off
    atexit(cleanup);
    if (mkdir(g_cg, 0755) != 0) FAIL("limits", g_cg);
    files_make();
    listeners_make();

    // Very little, for try_limits; the real ones before the app runs.
    cg_put("pids.max", "%ld", 3);
    cg_put("memory.max", "%ld", PROBE_MEMORY);

    int say[2], go[2], ready[2], status[2], in[2];
    if (pipe2(say, O_CLOEXEC) || pipe2(go, O_CLOEXEC) || pipe2(ready, O_CLOEXEC) || pipe2(status, O_CLOEXEC) || pipe2(in, O_CLOEXEC))
        FAIL("setup", "pipe");
    pid_t init = syscall(SYS_clone, CLONE_NEWNS | CLONE_NEWPID | CLONE_NEWNET | SIGCHLD, 0, 0, 0, 0);
    if (init < 0) {
        // EINVAL does not say which.
        int e = errno;
        if (access("/proc/self/ns/pid", F_OK) != 0) fail("processes: the kernel has no PID namespaces");
        if (access("/proc/self/ns/net", F_OK) != 0) fail("network: the kernel has no network namespaces");
        errno = e;
        FAIL("files", "new namespaces");
    }
    if (init == 0) {
        signal(SIGALRM, SIG_DFL);
        g_say = say[1], g_go = go[0], g_status = status[1];
        close(say[0]), close(go[1]), close(ready[1]), close(status[0]), close(in[1]);
        close(g_tcp_fd), close(g_abstract_fd), close(lock);
        init_main(in, ready[0]);
    }
    close(say[1]), close(go[0]), close(ready[0]), close(status[1]), close(in[0]);
    cg_put("cgroup.procs", "%ld", init);
    if (write(ready[1], "g", 1) != 1) FAIL("setup", "init");
    close(ready[1]);

    char m[512];
    size_t n = 0;
    for (ssize_t r; n < sizeof m - 1 && !(n == 2 && !memcmp(m, "ok", 2)) && (r = read(say[0], m + n, sizeof m - 1 - n)) != 0;) {
        if (r < 0 && errno != EINTR) break;
        if (r > 0) n += r;
    }
    m[n] = 0;
    close(say[0]);
    if (strcmp(m, "ok")) {
        if (!strncmp(m, "fail ", 5)) fail("%s", m + 5);
        fail("setup: ended before it said anything");
    }
    // Nobody inside got here, whatever it thinks itself.
    if (accept(g_tcp_fd, NULL, NULL) >= 0 || accept(g_abstract_fd, NULL, NULL) >= 0) fail("network: a connection came out");
    close(g_tcp_fd), close(g_abstract_fd);

    cg_put("memory.max", "%ld", o_memory);
    cg_put("memory.oom.group", "%ld", 1);  // over it: the whole app, nothing else
    cg_put("pids.max", "%ld", o_pids);
    if (cg_get("memory.max") > o_memory || cg_get("memory.max") <= 0 || cg_get("pids.max") != o_pids ||
        get(CG_APPS "/cpu.weight") != 20 || get(CG_APPS "/pids.max") != o_all_pids || get(CG_APPS "/memory.max") <= 0)
        fail("limits: not what was set");
    alarm(0);
    dprintf(1, "confine: ok user,files,processes,network,limits,syscalls\n");
    if (write(go[1], "g", 1) != 1) FAIL("setup", "the app");
    close(go[1]);
    // The app has stdout and stderr now; this process says nothing more.

    // Until the app has ended, or stdin has closed and it had time to.
    int st = -1, left = -1;
    struct pollfd p[2] = {{status[0], POLLIN, 0}, {0, POLLIN, 0}};
    for (;;) {
        int r = poll(p, 2, left);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        if (p[0].revents) {
            if (read(status[0], &st, sizeof st) != sizeof st) st = -1;
            break;
        }
        if (p[1].revents) {
            char b[512];
            if (read(0, b, sizeof b) <= 0) {  // what comes before that is not for the app
                close(in[1]);
                p[1].fd = -1;
                left = GRACE_MS;
            }
        }
    }
    // atexit: what it left behind goes too.
    if (st == -1) return 128 + SIGKILL;
    return WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
}
