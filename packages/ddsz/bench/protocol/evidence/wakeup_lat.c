// Cross-thread wakeup latency on one CPU: a spinner sends while a poller
// blocks. Isolates the kernel/scheduler floor that the default-mode receive
// handoff inherits.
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

static int tx_fd, rx_fd;
static struct sockaddr_in rx_addr;
static int iterations;
static int spin_us;
static uint64_t lat[200000];

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void *sender(void *arg) {
    (void)arg;
    for (int i = 0; i < iterations; i++) {
        uint64_t start = now_ns();
        while (now_ns() - start < (uint64_t)spin_us * 1000ull) {
        }
        uint64_t stamp = now_ns();
        if (sendto(tx_fd, &stamp, sizeof stamp, 0,
                   (struct sockaddr *)&rx_addr, sizeof rx_addr) < 0) {
            perror("sendto");
            exit(1);
        }
    }
    return NULL;
}

static int cmp(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}

int main(int argc, char **argv) {
    int cpu = argc > 1 ? atoi(argv[1]) : 13;
    iterations = argc > 2 ? atoi(argv[2]) : 2000;
    spin_us = argc > 3 ? atoi(argv[3]) : 200;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    if (sched_setaffinity(0, sizeof set, &set) != 0) {
        perror("sched_setaffinity");
        return 1;
    }
    rx_fd = socket(AF_INET, SOCK_DGRAM, 0);
    tx_fd = socket(AF_INET, SOCK_DGRAM, 0);
    memset(&rx_addr, 0, sizeof rx_addr);
    rx_addr.sin_family = AF_INET;
    rx_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(rx_fd, (struct sockaddr *)&rx_addr, sizeof rx_addr) != 0) {
        perror("bind");
        return 1;
    }
    socklen_t len = sizeof rx_addr;
    if (getsockname(rx_fd, (struct sockaddr *)&rx_addr, &len) != 0) {
        perror("getsockname");
        return 1;
    }
    pthread_t thread;
    pthread_create(&thread, NULL, sender, NULL);
    for (int i = 0; i < iterations; i++) {
        uint64_t stamp = 0;
        if (recvfrom(rx_fd, &stamp, sizeof stamp, 0, NULL, NULL) != sizeof stamp) {
            perror("recvfrom");
            return 1;
        }
        lat[i] = now_ns() - stamp;
    }
    pthread_join(thread, NULL);
    qsort(lat, iterations, sizeof lat[0], cmp);
    printf("{\"cpu\":%d,\"iterations\":%d,\"spin_us\":%d,\"p50_ns\":%llu,"
           "\"p99_ns\":%llu,\"max_ns\":%llu}\n",
           cpu, iterations, spin_us, (unsigned long long)lat[iterations / 2],
           (unsigned long long)lat[iterations * 99 / 100],
           (unsigned long long)lat[iterations - 1]);
    return 0;
}
