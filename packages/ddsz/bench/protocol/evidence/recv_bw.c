// Raw UDP receive bandwidth: recvmmsg with 32 buffers of 64 KiB.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int port;
static uint64_t seconds_ns = 2000000000ull;
static size_t payload = 9600;
static int rcvbuf_mb = 4;

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void pin(int cpu) {
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    if (sched_setaffinity(0, sizeof set, &set) != 0) {
        perror("sched_setaffinity");
        exit(1);
    }
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: %s <send|recv> <cpu> [seconds] [payload] [rcvbuf_mb]\n", argv[0]);
        return 2;
    }
    int send_mode = strcmp(argv[1], "send") == 0;
    pin(atoi(argv[2]));
    if (argc > 3) seconds_ns = (uint64_t)atof(argv[3]) * 1000000000ull;
    if (argc > 4) payload = (size_t)atoi(argv[4]);
    if (argc > 5) rcvbuf_mb = atoi(argv[5]);
    if (argc > 6) port = atoi(argv[6]);

    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) { perror("socket"); return 1; }
    if (!send_mode) {
        int buf = rcvbuf_mb * 1024 * 1024;
        if (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, sizeof buf) != 0) perror("SO_RCVBUF");
    }
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons((uint16_t)port);
    if (send_mode) {
        uint64_t start = now_ns();
        uint64_t sent = 0;
        while (now_ns() - start < seconds_ns) {
            for (int i = 0; i < 32; i++) {
                if (sendto(fd, &start, payload, 0, (struct sockaddr *)&addr, sizeof addr) < 0) {
                    perror("sendto");
                    return 1;
                }
                sent += payload;
            }
        }
        uint64_t elapsed = now_ns() - start;
        printf("{\"role\":\"send\",\"bytes\":%llu,\"gbps\":%.3f}\n",
               (unsigned long long)sent, (double)sent / (double)elapsed);
        return 0;
    }

    if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0) { perror("bind"); return 1; }
    socklen_t len = sizeof addr;
    if (getsockname(fd, (struct sockaddr *)&addr, &len) != 0) { perror("getsockname"); return 1; }
    printf("{\"role\":\"recv-ready\",\"port\":%d}\n", ntohs(addr.sin_port));
    fflush(stdout);

    enum { N = 32 };
    static uint8_t storage[N][65536];
    struct mmsghdr msgs[N];
    struct iovec iov[N];
    struct sockaddr_in src[N];
    memset(msgs, 0, sizeof msgs);
    for (int i = 0; i < N; i++) {
        iov[i].iov_base = storage[i];
        iov[i].iov_len = sizeof storage[i];
        msgs[i].msg_hdr.msg_name = &src[i];
        msgs[i].msg_hdr.msg_namelen = sizeof src[i];
        msgs[i].msg_hdr.msg_iov = &iov[i];
        msgs[i].msg_hdr.msg_iovlen = 1;
    }
    uint64_t start = now_ns();
    uint64_t bytes = 0, packets = 0;
    while (now_ns() - start < seconds_ns) {
        int n = recvmmsg(fd, msgs, N, 0, NULL);
        if (n <= 0) { perror("recvmmsg"); return 1; }
        packets += (uint64_t)n;
        for (int i = 0; i < n; i++) bytes += msgs[i].msg_len;
        for (int i = 0; i < n; i++) msgs[i].msg_len = 0;
    }
    uint64_t elapsed = now_ns() - start;
    printf("{\"role\":\"recv\",\"bytes\":%llu,\"packets\":%llu,\"gbps\":%.3f,\"pps\":%.0f}\n",
           (unsigned long long)bytes, (unsigned long long)packets,
           (double)bytes / (double)elapsed, (double)packets * 1e9 / (double)elapsed);
    return 0;
}
