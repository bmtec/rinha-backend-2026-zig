#define _GNU_SOURCE

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

typedef struct {
    uint32_t events;
    uint64_t data;
} zig_event_t;

typedef struct {
    int kind;
    int fd;
} zig_recvfd_result_t;

const char *zig_getenv(const char *key) {
    const char *value = getenv(key);
    return value && *value ? value : NULL;
}

int zig_env_int(const char *key, int def) {
    const char *value = getenv(key);
    if (!value || !*value) return def;
    char *end = NULL;
    long n = strtol(value, &end, 10);
    return end && *end == '\0' ? (int)n : def;
}

void zig_ignore_sigpipe(void) {
    signal(SIGPIPE, SIG_IGN);
}

void zig_sleep_ms(long ms) {
    struct timespec ts = {
        .tv_sec = ms / 1000,
        .tv_nsec = (ms % 1000) * 1000000L,
    };
    while (nanosleep(&ts, &ts) < 0 && errno == EINTR) {}
}

void zig_close_fd(int fd) {
    if (fd >= 0) close(fd);
}

void zig_set_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static void set_flag(int fd, int level, int opt) {
    int one = 1;
    (void)setsockopt(fd, level, opt, &one, sizeof(one));
}

void zig_set_tcp_nodelay(int fd) {
    set_flag(fd, IPPROTO_TCP, TCP_NODELAY);
}

void zig_set_quickack(int fd) {
#ifdef TCP_QUICKACK
    set_flag(fd, IPPROTO_TCP, TCP_QUICKACK);
#else
    (void)fd;
#endif
}

int zig_uds_listener(const char *path, int backlog, int seqpacket) {
    unlink(path);
    int type = seqpacket ? SOCK_SEQPACKET : SOCK_STREAM;
    int fd = socket(AF_UNIX, type | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    size_t n = strlen(path);
    if (n >= sizeof(addr.sun_path)) {
        close(fd);
        errno = ENAMETOOLONG;
        return -1;
    }
    memcpy(addr.sun_path, path, n + 1);
    socklen_t len = (socklen_t)(sizeof(sa_family_t) + n + 1);
    if (bind(fd, (struct sockaddr *)&addr, len) < 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, backlog) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

int zig_accept_nb(int fd) {
    int c = accept4(fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
    if (c >= 0) return c;
    if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
    return -1;
}

ssize_t zig_read_nb(int fd, uint8_t *buf, size_t len) {
    for (;;) {
        ssize_t n = recv(fd, buf, len, 0);
        if (n > 0) return n;
        if (n == 0) return 0;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
        return -1;
    }
}

int zig_write_all_nb(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, MSG_NOSIGNAL);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return 0;
    }
    return 1;
}

zig_recvfd_result_t zig_recv_fd_nb(int channel) {
    char byte = 0;
    struct iovec iov = {
        .iov_base = &byte,
        .iov_len = 1,
    };
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(sizeof(int))];
    } cmsg;
    memset(&cmsg, 0, sizeof(cmsg));

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cmsg.buf;
    msg.msg_controllen = sizeof(cmsg.buf);

    for (;;) {
        ssize_t n = recvmsg(channel, &msg, MSG_DONTWAIT);
        if (n == 0) return (zig_recvfd_result_t){.kind = 2, .fd = -1};
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) return (zig_recvfd_result_t){.kind = 1, .fd = -1};
            return (zig_recvfd_result_t){.kind = 2, .fd = -1};
        }
        struct cmsghdr *hdr = CMSG_FIRSTHDR(&msg);
        if (!hdr) continue;
        if (hdr->cmsg_level == SOL_SOCKET && hdr->cmsg_type == SCM_RIGHTS) {
            int fd = -1;
            memcpy(&fd, CMSG_DATA(hdr), sizeof(int));
            return (zig_recvfd_result_t){.kind = 0, .fd = fd};
        }
    }
}

int zig_epoll_create(void) {
    return epoll_create1(EPOLL_CLOEXEC);
}

int zig_epoll_add(int epfd, int fd, uint32_t events, uint64_t data) {
    struct epoll_event ev = {
        .events = events,
        .data.u64 = data,
    };
    return epoll_ctl(epfd, EPOLL_CTL_ADD, fd, &ev);
}

int zig_epoll_del(int epfd, int fd) {
    return epoll_ctl(epfd, EPOLL_CTL_DEL, fd, NULL);
}

static int epoll_wait_us_inner(int epfd, struct epoll_event *events, int maxevents, int timeout_us) {
    if (timeout_us < 0) return epoll_wait(epfd, events, maxevents, -1);
    if (timeout_us == 0) return epoll_wait(epfd, events, maxevents, 0);
#ifdef SYS_epoll_pwait2
    struct timespec ts = {
        .tv_sec = timeout_us / 1000000,
        .tv_nsec = (long)(timeout_us % 1000000) * 1000L,
    };
    int rc = (int)syscall(SYS_epoll_pwait2, epfd, events, maxevents, &ts, NULL, sizeof(sigset_t));
    if (rc >= 0 || errno != ENOSYS) return rc;
#endif
    int timeout_ms = (timeout_us + 999) / 1000;
    return epoll_wait(epfd, events, maxevents, timeout_ms);
}

int zig_epoll_wait_us(int epfd, zig_event_t *out, int maxevents, int timeout_us) {
    struct epoll_event tmp[1024];
    if (maxevents > 1024) maxevents = 1024;
    int n = epoll_wait_us_inner(epfd, tmp, maxevents, timeout_us);
    if (n <= 0) return n;
    for (int i = 0; i < n; i++) {
        out[i].events = tmp[i].events;
        out[i].data = tmp[i].data.u64;
    }
    return n;
}

int zig_open_ro(const char *path) {
    return open(path, O_RDONLY | O_CLOEXEC);
}

ssize_t zig_file_size(int fd) {
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size <= 0) return -1;
    return (ssize_t)st.st_size;
}

void *zig_mmap_ro(int fd, size_t len) {
    void *p = mmap(NULL, len, PROT_READ, MAP_PRIVATE, fd, 0);
    return p == MAP_FAILED ? NULL : p;
}

void zig_madvise_mlock(const void *addr, size_t len) {
    (void)madvise((void *)addr, len, MADV_WILLNEED);
    (void)mlock(addr, len);
}
