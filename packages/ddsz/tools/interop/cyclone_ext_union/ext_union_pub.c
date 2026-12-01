#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dds/dds.h>
#include "ExtUnionSample.h"

int main(int argc, char **argv) {
    const char *topic_name = argc > 1 ? argv[1] : "ddsz/interop_ext_union";
    int seconds = argc > 2 ? atoi(argv[2]) : 5;
    dds_domainid_t domain = argc > 3 ? (dds_domainid_t)atoi(argv[3]) : 0;
    dds_entity_t pp = dds_create_participant(domain, NULL, NULL);
    if (pp < 0) { fprintf(stderr, "create participant: %s\n", dds_strretcode(pp)); return 1; }
    dds_entity_t topic = dds_create_topic(pp, &ddsz_interop_ExtUnionSample_desc, topic_name, NULL, NULL);
    if (topic < 0) { fprintf(stderr, "create topic: %s\n", dds_strretcode(topic)); return 1; }
    dds_qos_t *qos = dds_create_qos();
    dds_qset_reliability(qos, DDS_RELIABILITY_BEST_EFFORT, DDS_SECS(1));
    dds_data_representation_id_t representation = DDS_DATA_REPRESENTATION_XCDR2;
    dds_qset_data_representation(qos, 1, &representation);
    dds_entity_t wr = dds_create_writer(pp, topic, qos, NULL);
    dds_delete_qos(qos);
    if (wr < 0) { fprintf(stderr, "create writer: %s\n", dds_strretcode(wr)); return 1; }

    ddsz_interop_ExtUnionSample sample;
    memset(&sample, 0, sizeof(sample));
    char default_text[] = "x";
    unsigned long written = 0;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        sample.seq = (uint32_t)written;
        if (written % 2 == 0) {
            sample.f._d = 1;
            sample.f._u.one = (int32_t)written;
            sample.a._d = 1;
            sample.a._u.one = (int32_t)(written + 1);
        } else {
            sample.f._d = 99;
            sample.f._u.other = (double)written * 0.5;
            sample.a._d = 99;
            sample.a._u.other = default_text;
        }
        dds_return_t rc = dds_write(wr, &sample);
        if (rc == DDS_RETCODE_OK) written++;
        dds_sleepfor(DDS_MSECS(100));
    }
    dds_return_t matched = dds_get_matched_subscriptions(wr, NULL, 0);
    if (matched < 0) matched = 0;
    printf("EXT_UNION_PUB wrote=%lu matched=%ld\n", written, (long)matched);
    fflush(stdout);
    dds_delete(pp);
    return 0;
}
