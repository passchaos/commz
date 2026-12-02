// Direct iceoryx 1.x pub/sub ping-pong (checked payload), same shape as the
// ddsz/CycloneDDS/FastDDS checked adapters: role count payload timeout_s.
#include "iceoryx_binding_c/api.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define WARMUP 500
#define MAX_PAYLOAD (1024 * 1024)

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static int cmp_u64(const void* a, const void* b) {
    uint64_t x = *(const uint64_t*)a, y = *(const uint64_t*)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

static void fill_pattern(uint8_t* buf, uint32_t payload) {
    for (uint32_t i = 16; i < payload; ++i) buf[i] = (uint8_t)(0xAB ^ (i * 31u));
}

int main(int argc, char** argv) {
    if (argc != 5) {
        fprintf(stderr, "usage: %s <pong|ping> <count> <payload> <timeout_s>\n", argv[0]);
        return 2;
    }
    const int pong = strcmp(argv[1], "pong") == 0;
    const uint64_t count = strtoull(argv[2], 0, 10);
    const uint32_t payload = (uint32_t)strtoul(argv[3], 0, 10);
    const uint64_t timeout_ns = strtoull(argv[4], 0, 10) * 1000000000ull;
    if (payload < 16 || payload > MAX_PAYLOAD || count == 0) {
        fprintf(stderr, "invalid workload\n");
        return 2;
    }

    iox_runtime_init(pong ? "ddsz-iox-pong" : "ddsz-iox-ping");

    static iox_pub_storage_t pub_storage;
    static iox_sub_storage_t sub_storage;
    iox_pub_t pub = iox_pub_init(&pub_storage, "ddsz", "bench", pong ? "pong" : "ping", NULL);
    iox_sub_t sub = iox_sub_init(&sub_storage, "ddsz", "bench", pong ? "ping" : "pong", NULL);

    const uint64_t deadline = now_ns() + timeout_ns;
    // Wait for the peer's subscription and our subscription before starting.
    while (!iox_pub_has_subscribers(pub)) {
        if (now_ns() > deadline) {
            fprintf(stderr, "match timeout\n");
            return 4;
        }
        struct timespec ts = {0, 200000};
        nanosleep(&ts, NULL);
    }
    while (iox_sub_get_subscription_state(sub) != SubscribeState_SUBSCRIBED) {
        if (now_ns() > deadline) {
            fprintf(stderr, "subscribe timeout\n");
            return 4;
        }
        struct timespec ts = {0, 200000};
        nanosleep(&ts, NULL);
    }
    printf("{\"ready\":true,\"engine\":\"iceoryx-2.0.6\",\"role\":\"%s\"}\n", pong ? "pong" : "ping");
    fflush(stdout);

    uint8_t* expected = malloc(payload);
    fill_pattern(expected, payload);

    if (pong) {
        uint64_t received = 0;
        uint64_t spins = 0;
        while (received < count + WARMUP) {
            const void* chunk = NULL;
            if (iox_sub_take_chunk(sub, &chunk) == ChunkReceiveResult_SUCCESS) {
                const uint8_t* in = chunk;
                if (memcmp(in + 16, expected + 16, payload - 16) != 0) {
                    fprintf(stderr, "payload mismatch\n");
                    return 5;
                }
                void* out = NULL;
                if (iox_pub_loan_chunk(pub, &out, payload) != AllocationResult_SUCCESS) {
                    fprintf(stderr, "loan failed\n");
                    return 6;
                }
                memcpy(out, in, payload);
                iox_pub_publish_chunk(pub, out);
                iox_sub_release_chunk(sub, chunk);
                received += 1;
                spins = 0;
                continue;
            }
            spins += 1;
            if ((spins & 0xff) == 0 && now_ns() > deadline) {
                fprintf(stderr, "pong timeout at %llu\n", (unsigned long long)received);
                return 7;
            }
        }
        printf("{\"engine\":\"iceoryx-2.0.6\",\"role\":\"pong\",\"received\":%llu,\"wrong\":0}\n",
               (unsigned long long)received);
        free(expected);
        return 0;
    }

    uint64_t* rtts = malloc(sizeof(uint64_t) * count);
    uint8_t* sent = malloc(payload);
    fill_pattern(sent, payload);
    uint64_t samples = 0;
    uint64_t spins = 0;
    for (uint64_t i = 0; i < count + WARMUP; ++i) {
        const uint64_t t0 = now_ns();
        memcpy(sent, &i, sizeof(i));
        memcpy(sent + 8, &t0, sizeof(t0));
        void* out = NULL;
        if (iox_pub_loan_chunk(pub, &out, payload) != AllocationResult_SUCCESS) {
            fprintf(stderr, "loan failed\n");
            return 6;
        }
        memcpy(out, sent, payload);
        iox_pub_publish_chunk(pub, out);
        for (;;) {
            const void* chunk = NULL;
            if (iox_sub_take_chunk(sub, &chunk) == ChunkReceiveResult_SUCCESS) {
                if (memcmp(chunk, sent, payload) != 0) {
                    fprintf(stderr, "payload mismatch\n");
                    return 5;
                }
                iox_sub_release_chunk(sub, chunk);
                break;
            }
            spins += 1;
            if ((spins & 0xff) == 0 && now_ns() > deadline) {
                fprintf(stderr, "reply timeout\n");
                return 7;
            }
        }
        if (i >= WARMUP) rtts[samples++] = now_ns() - t0;
    }
    qsort(rtts, samples, sizeof(uint64_t), cmp_u64);
    printf("{\"engine\":\"iceoryx-2.0.6\",\"role\":\"ping\",\"count\":%llu,\"bytes\":%u,"
           "\"p50_ns\":%llu,\"p99_ns\":%llu,\"wrong\":0}\n",
           (unsigned long long)samples, payload, (unsigned long long)rtts[samples / 2],
           (unsigned long long)rtts[(samples * 99) / 100]);
    free(rtts);
    free(sent);
    free(expected);
    return 0;
}
