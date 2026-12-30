/*
 * A disk that loses data, for spec/e2e/lossy_disk.py. Each process of a run loads this library
 * (LD_PRELOAD). It counts the files below DISK_ROOT that a process closes after it wrote them.
 *
 *   DISK_LOG    gets one line for each event: "W <number> <inode> <path>" for a written file,
 *               "S <inode>" for a file that is on the disk (fsync), "A" when all files are (sync)
 *   DISK_EMPTY  the number of the file that is empty after its close, without an error
 *   DISK_FILE   the same for the first file with a path that ends with this text
 *   DISK_POWER  the number of the file at which the power goes off: SIGKILL for all processes
 *   DISK_MAIN   the process that gets SIGKILL first, so that it cannot clean up
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#define FDS 4096
static char is_synced[FDS];

static int number_of(const char *name) {
    const char *value = getenv(name);
    return value ? atoi(value) : 0;
}

/* Raw system calls: these files are not a part of the disk */
static void log_line(const char *line) {
    const char *path = getenv("DISK_LOG");
    int fd = path ? syscall(SYS_openat, AT_FDCWD, path, O_WRONLY | O_APPEND | O_CREAT, 0644) : -1;
    if (fd < 0) return;
    if (syscall(SYS_write, fd, line, strlen(line)) < 0) abort();
    syscall(SYS_close, fd);
}

static int next_number(void) {
    char path[PATH_MAX], text[16] = {0};
    int number;
    snprintf(path, sizeof path, "%s.count", getenv("DISK_LOG"));
    int fd = syscall(SYS_openat, AT_FDCWD, path, O_RDWR | O_CREAT, 0644);
    if (fd < 0) return -1;
    syscall(SYS_flock, fd, LOCK_EX);
    if (syscall(SYS_pread64, fd, text, sizeof text - 1, 0) < 0) abort();
    number = atoi(text) + 1;
    snprintf(text, sizeof text, "%d", number);
    if (syscall(SYS_pwrite64, fd, text, strlen(text), 0) < 0) abort();
    syscall(SYS_close, fd); /* this also releases the lock */
    return number;
}

static void log_synced(int fd) {
    struct stat st;
    char line[64];
    if (getenv("DISK_ROOT") == NULL || fstat(fd, &st) != 0) return;
    snprintf(line, sizeof line, "S %lu\n", (unsigned long)st.st_ino);
    log_line(line);
    if (fd < FDS) is_synced[fd] = 1;
}

/* Is this the first file with a path that ends with DISK_FILE? */
static int is_chosen(const char *path) {
    const char *end = getenv("DISK_FILE");
    char done[PATH_MAX];
    int fd;
    if (end == NULL || strlen(path) < strlen(end) || strcmp(path + strlen(path) - strlen(end), end) != 0) return 0;
    snprintf(done, sizeof done, "%s.chosen", getenv("DISK_LOG"));
    fd = syscall(SYS_openat, AT_FDCWD, done, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd >= 0) syscall(SYS_close, fd);
    return fd >= 0;
}

static void before_close(int fd) {
    const char *root = getenv("DISK_ROOT");
    char link[64], path[PATH_MAX], line[PATH_MAX + 64];
    struct stat st;
    int flags, number;
    ssize_t size;
    if (root == NULL || getenv("DISK_LOG") == NULL || fd < 0) return;
    flags = fcntl(fd, F_GETFL);
    if (flags < 0 || (flags & O_ACCMODE) == O_RDONLY || (flags & O_PATH)) return;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size == 0 || st.st_nlink == 0) return;
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    size = readlink(link, path, sizeof path - 1);
    if (size <= 0) return;
    path[size] = 0;
    if (strncmp(path, root, strlen(root)) != 0) return;

    number = next_number();
    snprintf(line, sizeof line, "W %d %lu %s\n", number, (unsigned long)st.st_ino, path);
    log_line(line);
    if (fd < FDS && is_synced[fd]) {
        snprintf(line, sizeof line, "S %lu\n", (unsigned long)st.st_ino);
        log_line(line);
    }
    if ((number == number_of("DISK_EMPTY") || is_chosen(path)) && ftruncate(fd, 0) != 0) abort();
    if (number == number_of("DISK_POWER")) {
        kill(number_of("DISK_MAIN"), SIGKILL);
        kill(0, SIGKILL);
    }
}

#define REAL(name) ((__typeof__(&name))dlsym(RTLD_NEXT, #name))

int close(int fd) {
    before_close(fd);
    if (fd >= 0 && fd < FDS) is_synced[fd] = 0;
    return REAL(close)(fd);
}

int fclose(FILE *file) {
    fflush(file);
    before_close(fileno(file));
    return REAL(fclose)(file);
}

int fsync(int fd) {
    int result = REAL(fsync)(fd);
    log_synced(fd);
    return result;
}

int fdatasync(int fd) {
    int result = REAL(fdatasync)(fd);
    log_synced(fd);
    return result;
}

int syncfs(int fd) {
    int result = REAL(syncfs)(fd);
    if (getenv("DISK_ROOT")) log_line("A\n");
    return result;
}

void sync(void) {
    REAL(sync)();
    if (getenv("DISK_ROOT")) log_line("A\n");
}
