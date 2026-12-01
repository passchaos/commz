#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dds/dds.h>
#include "UnboundedSample.h"

int main(int argc, char **argv) {
    int seconds = argc > 1 ? atoi(argv[1]) : 5;
    dds_domainid_t domain = argc > 2 ? (dds_domainid_t)atoi(argv[2]) : 0;
    dds_entity_t pp = dds_create_participant(domain, NULL, NULL);
    if (pp < 0) { fprintf(stderr, "create participant: %s\n", dds_strretcode(pp)); return 1; }
    dds_entity_t topic = dds_create_topic(pp, &UnboundedSample_desc, "ddsz/bounded", NULL, NULL);
    if (topic < 0) { fprintf(stderr, "create topic: %s\n", dds_strretcode(topic)); return 1; }
    dds_qos_t *qos = dds_create_qos();
    dds_qset_reliability(qos, DDS_RELIABILITY_RELIABLE, DDS_SECS(2));
    dds_qset_history(qos, DDS_HISTORY_KEEP_LAST, 8);
    dds_entity_t wr = dds_create_writer(pp, topic, qos, NULL);
    dds_delete_qos(qos);
    if (wr < 0) { fprintf(stderr, "create writer: %s\n", dds_strretcode(wr)); return 1; }

    dds_time_t match_deadline = dds_time() + DDS_SECS(5);
    while (dds_get_matched_subscriptions(wr, NULL, 0) == 0 && dds_time() < match_deadline) {
        dds_sleepfor(DDS_MSECS(10));
    }

    UnboundedSample sample;
    memset(&sample, 0, sizeof(sample));
    sample.name = "abc";
    unsigned long written = 0;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        sample.key = (uint32_t)written;
        dds_return_t rc = dds_write(wr, &sample);
        if (rc == DDS_RETCODE_OK) written++;
        dds_sleepfor(DDS_MSECS(10));
    }
    dds_return_t matched = dds_get_matched_subscriptions(wr, NULL, 0);
    if (matched < 0) matched = 0;
    printf("UNBOUNDED_PUB wrote=%lu matched=%ld\n", written, (long) matched);
    fflush(stdout);
    dds_delete(pp);
    return 0;
}
