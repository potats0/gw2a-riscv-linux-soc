/* ============================================================================
 * Minimal Zero-Libc RV32IMA Linux Userspace /init (PID 1, U-mode under Sv32)
 * Compiles with Ubuntu's riscv64-linux-gnu-gcc (-march=rv32ima -mabi=ilp32)
 * ============================================================================ */
#include <stdint.h>

/* Linux RISC-V 32-bit syscall numbers (asm-generic/unistd.h) */
#define SYS_dup3      24
#define SYS_mount     40
#define SYS_openat    56
#define SYS_close     57
#define SYS_getdents64 61
#define SYS_read      63
#define SYS_write     64
#define SYS_exit      93
#define SYS_uname     160
#define SYS_reboot    142

#define AT_FDCWD      (-100)
#define O_RDONLY      0
#define O_RDWR        2
#define O_DIRECTORY   0x10000

struct new_utsname {
    char sysname[65];
    char nodename[65];
    char release[65];
    char version[65];
    char machine[65];
    char domainname[65];
};

struct linux_dirent64 {
    uint64_t d_ino;
    int64_t  d_off;
    uint16_t d_reclen;
    uint8_t  d_type;
    char     d_name[];
};

static long syscall6(long n, long a0, long a1, long a2, long a3, long a4, long a5) {
    register long ra7 __asm__("a7") = n;
    register long ra0 __asm__("a0") = a0;
    register long ra1 __asm__("a1") = a1;
    register long ra2 __asm__("a2") = a2;
    register long ra3 __asm__("a3") = a3;
    register long ra4 __asm__("a4") = a4;
    register long ra5 __asm__("a5") = a5;
    __asm__ __volatile__("ecall"
                         : "+r"(ra0)
                         : "r"(ra1), "r"(ra2), "r"(ra3), "r"(ra4), "r"(ra5), "r"(ra7)
                         : "memory");
    return ra0;
}

static long sys_dup3(int oldfd, int newfd, int fl)       { return syscall6(SYS_dup3, oldfd, newfd, fl, 0, 0, 0); }
static long sys_write(int fd, const void *buf, long len) { return syscall6(SYS_write, fd, (long)buf, len, 0, 0, 0); }
static long sys_read(int fd, void *buf, long len)        { return syscall6(SYS_read, fd, (long)buf, len, 0, 0, 0); }
static long sys_openat(int dfd, const char *p, int fl)   { return syscall6(SYS_openat, dfd, (long)p, fl, 0, 0, 0); }
static long sys_close(int fd)                            { return syscall6(SYS_close, fd, 0, 0, 0, 0, 0); }
static long sys_mount(const char *s, const char *t, const char *fs) {
    return syscall6(SYS_mount, (long)s, (long)t, (long)fs, 0, 0, 0);
}
static long sys_uname(struct new_utsname *u)             { return syscall6(SYS_uname, (long)u, 0, 0, 0, 0, 0); }
static long sys_getdents64(int fd, void *buf, long cnt)  { return syscall6(SYS_getdents64, fd, (long)buf, cnt, 0, 0, 0); }

static int slen(const char *s) { int n = 0; while (s[n]) n++; return n; }
static int seq(const char *a, const char *b) {
    while (*a && *a == *b) { a++; b++; }
    return (*a == 0 && *b == 0);
}
static int sprefix(const char *s, const char *p) {
    while (*p) { if (*s++ != *p++) return 0; }
    return 1;
}

static void puts_s(const char *s) { sys_write(1, s, slen(s)); }

static void cat_file(const char *path) {
    int fd = (int)sys_openat(AT_FDCWD, path, O_RDONLY);
    if (fd < 0) {
        puts_s("cat: cannot open ");
        puts_s(path);
        puts_s("\n");
        return;
    }
    char buf[256];
    long n;
    while ((n = sys_read(fd, buf, sizeof(buf))) > 0) {
        sys_write(1, buf, n);
    }
    sys_close(fd);
}

static void ls_dir(const char *path) {
    int fd = (int)sys_openat(AT_FDCWD, path, O_RDONLY | O_DIRECTORY);
    if (fd < 0) {
        puts_s("ls: cannot open ");
        puts_s(path);
        puts_s("\n");
        return;
    }
    char buf[1024];
    long n;
    while ((n = sys_getdents64(fd, buf, sizeof(buf))) > 0) {
        long pos = 0;
        while (pos < n) {
            struct linux_dirent64 *d = (struct linux_dirent64 *)(buf + pos);
            puts_s(d->d_name);
            puts_s("  ");
            pos += d->d_reclen;
        }
    }
    puts_s("\n");
    sys_close(fd);
}

static void cmd_uname(void) {
    struct new_utsname u;
    if (sys_uname(&u) == 0) {
        puts_s(u.sysname); puts_s(" ");
        puts_s(u.nodename); puts_s(" ");
        puts_s(u.release); puts_s(" ");
        puts_s(u.version); puts_s(" ");
        puts_s(u.machine); puts_s("\n");
    }
}

void _start(void) {
    sys_mount("proc", "/proc", "proc");
    sys_mount("sysfs", "/sys", "sysfs");
    sys_mount("devtmpfs", "/dev", "devtmpfs");

    /* Attach stdin/stdout/stderr to /dev/console (or /dev/ttyS0) after mounting devtmpfs */
    int cfd = (int)sys_openat(AT_FDCWD, "/dev/console", O_RDWR);
    if (cfd < 0) cfd = (int)sys_openat(AT_FDCWD, "/dev/ttyS0", O_RDWR);
    if (cfd >= 0) {
        if (cfd != 0) sys_dup3(cfd, 0, 0);
        if (cfd != 1) sys_dup3(cfd, 1, 0);
        if (cfd != 2) sys_dup3(cfd, 2, 0);
        if (cfd > 2)  sys_close(cfd);
    }

    puts_s("\n==================================================\n");
    puts_s(" Welcome to Lichuang-G1 RISC-V Linux (Sv32 MMU)!\n");
    puts_s(" ");
    cmd_uname();
    puts_s("==================================================\n");
    puts_s("Type 'help' for commands (uname, cpu, mem, ls, cat, dev).\n\n");

    char line[128];
    for (;;) {
        puts_s("g1-linux# ");
        long n = sys_read(0, line, sizeof(line) - 1);
        if (n <= 0) continue;
        while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) n--;
        line[n] = 0;
        if (n == 0) continue;

        if (seq(line, "help")) {
            puts_s("Commands: help, uname, cpu, mem, dev, ls [path], cat <file>, echo <text>\n");
        } else if (seq(line, "uname")) {
            cmd_uname();
        } else if (seq(line, "cpu")) {
            cat_file("/proc/cpuinfo");
        } else if (seq(line, "mem")) {
            cat_file("/proc/meminfo");
        } else if (seq(line, "dev")) {
            ls_dir("/dev");
        } else if (seq(line, "ls")) {
            ls_dir("/");
        } else if (sprefix(line, "ls ")) {
            ls_dir(line + 3);
        } else if (sprefix(line, "cat ")) {
            cat_file(line + 4);
        } else if (sprefix(line, "echo ")) {
            puts_s(line + 5);
            puts_s("\n");
        } else {
            puts_s("Unknown command: ");
            puts_s(line);
            puts_s("\n");
        }
    }
}
