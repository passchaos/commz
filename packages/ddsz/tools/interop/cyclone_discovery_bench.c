// CycloneDDS discovery convergence oracle.
//
// Creates two participants in one process, a writer and a reader, and
// measures the time until both report a matched endpoint. Mirrors
// `ddsz-bench discovery` and fastdds_discovery_bench.cpp.
#include "dds/dds.h"
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

typedef struct BenchSample {
    uint32_t seq;
} BenchSample;

// Hand-written descriptor for `struct BenchSample { unsigned long seq; };`
// (the idlc-generated form for a single 4-byte member).
static const uint32_t bench_sample_ops[] = {
    DDS_OP_ADR | DDS_OP_TYPE_4BY, offsetof(BenchSample, seq), DDS_OP_RTS
};

static const dds_topic_descriptor_t bench_sample_desc = {
    .m_size = sizeof(BenchSample),
    .m_align = sizeof(uint32_t),
    .m_flagset = 0,
    .m_nkeys = 0,
    .m_typename = "BenchSample",
    .m_keys = NULL,
    .m_nops = 3,
    .m_ops = bench_sample_ops,
    .m_meta = "",
};

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

static int cmp_double(const void* a, const void* b) {
    double da = *(const double*)a;
    double db = *(const double*)b;
    return (da > db) - (da < db);
}

static int run_once(int domain, double* elapsed_ms) {
    double start = now_ms();
    dds_entity_t p1 = dds_create_participant(domain, NULL, NULL);
    dds_entity_t p2 = dds_create_participant(domain, NULL, NULL);
    if (p1 < 0 || p2 < 0) return 0;
    dds_entity_t t1 = dds_create_topic(p1, &bench_sample_desc, "ddsz/bench/discovery", NULL, NULL);
    dds_entity_t t2 = dds_create_topic(p2, &bench_sample_desc, "ddsz/bench/discovery", NULL, NULL);
    if (t1 < 0 || t2 < 0) return 0;
    dds_entity_t writer = dds_create_writer(p1, t1, NULL, NULL);
    dds_entity_t reader = dds_create_reader(p2, t2, NULL, NULL);
    if (writer < 0 || reader < 0) return 0;

    int ok = 0;
    double deadline = start + 10000.0;
    while (now_ms() < deadline) {
        dds_publication_matched_status_t pub_status;
        dds_subscription_matched_status_t sub_status;
        if (dds_get_publication_matched_status(writer, &pub_status) == DDS_RETCODE_OK &&
            dds_get_subscription_matched_status(reader, &sub_status) == DDS_RETCODE_OK &&
            pub_status.current_count >= 1 && sub_status.current_count >= 1)
        {
            *elapsed_ms = now_ms() - start;
            ok = 1;
            break;
        }
        struct timespec sleep_ts = { .tv_sec = 0, .tv_nsec = 1000000 };
        nanosleep(&sleep_ts, NULL);
    }
    dds_delete(p2);
    dds_delete(p1);
    return ok;
}

int main(int argc, char** argv) {
    int domain = argc > 1 ? atoi(argv[1]) : 0;
    int runs = argc > 2 ? atoi(argv[2]) : 10;
    double samples[256];
    if (runs > (int)(sizeof(samples) / sizeof(samples[0]))) runs = (int)(sizeof(samples) / sizeof(samples[0]));
    for (int i = 0; i < runs; i++) {
        double ms = 0;
        if (!run_once(domain, &ms)) {
            fprintf(stderr, "discovery timed out\n");
            return 1;
        }
        printf("RESULT discovery matched_ms=%.1f\n", ms);
        samples[i] = ms;
        struct timespec sleep_ts = { .tv_sec = 0, .tv_nsec = 200000000 };
        nanosleep(&sleep_ts, NULL);
    }
    qsort(samples, (size_t)runs, sizeof(double), cmp_double);
    printf("RESULT discovery median_ms=%.1f min_ms=%.1f max_ms=%.1f\n",
        samples[runs / 2], samples[0], samples[runs - 1]);
    return 0;
}
