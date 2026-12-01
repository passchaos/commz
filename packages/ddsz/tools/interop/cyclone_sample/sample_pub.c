#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dds/dds.h>
#include "DdszSample.h"

int main(int argc, char **argv) {
    const char *topic_name = argc > 1 ? argv[1] : "ddsz/interop";
    int seconds = argc > 2 ? atoi(argv[2]) : 5;
    dds_domainid_t domain = argc > 3 ? (dds_domainid_t)atoi(argv[3]) : 0;
    dds_entity_t pp = dds_create_participant(domain, NULL, NULL);
    if (pp < 0) { fprintf(stderr, "create participant: %s\n", dds_strretcode(pp)); return 1; }
    dds_entity_t topic = dds_create_topic(pp, &DdszSample_desc, topic_name, NULL, NULL);
    if (topic < 0) { fprintf(stderr, "create topic: %s\n", dds_strretcode(topic)); return 1; }
    dds_qos_t *qos = dds_create_qos();
    dds_qset_reliability(qos, DDS_RELIABILITY_BEST_EFFORT, DDS_SECS(1));
    if (getenv("CYCLONE_XCDR2") != NULL) {
        dds_data_representation_id_t representation = DDS_DATA_REPRESENTATION_XCDR2;
        dds_qset_data_representation(qos, 1, &representation);
    }
    dds_entity_t wr = dds_create_writer(pp, topic, qos, NULL);
    dds_delete_qos(qos);
    if (wr < 0) { fprintf(stderr, "create writer: %s\n", dds_strretcode(wr)); return 1; }

    DdszSample sample;
    memset(&sample, 0, sizeof(sample));
    sample.key = 7;
    for (int i = 0; i < 8; i++) sample.baggage[i] = (uint8_t)(i + 1);

    unsigned long written = 0;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        sample.seq = (uint32_t)written;
        dds_return_t rc = dds_write(wr, &sample);
        if (rc == DDS_RETCODE_OK) written++;
        dds_sleepfor(DDS_MSECS(10));
    }
    dds_return_t matched = dds_get_matched_subscriptions(wr, NULL, 0);
    if (matched < 0) matched = 0;
    printf("SAMPLE_PUB wrote=%lu matched=%ld\n", written, (long) matched);
    fflush(stdout);
    dds_delete(pp);
    return 0;
}
