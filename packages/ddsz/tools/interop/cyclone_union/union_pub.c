#include <stdio.h>
#include <stdlib.h>
#include <dds/dds.h>
#include "UnionSample.h"

int main(int argc, char **argv) {
    const char *topic_name = argc > 1 ? argv[1] : "ddsz/union";
    int seconds = argc > 2 ? atoi(argv[2]) : 5;
    dds_domainid_t domain = argc > 3 ? (dds_domainid_t)atoi(argv[3]) : 0;
    dds_entity_t pp = dds_create_participant(domain, NULL, NULL);
    dds_entity_t topic = dds_create_topic(pp, &oracle_UnionSample_desc, topic_name, NULL, NULL);
    dds_qos_t *qos = dds_create_qos();
    dds_qset_reliability(qos, DDS_RELIABILITY_RELIABLE, DDS_SECS(1));
    dds_entity_t wr = dds_create_writer(pp, topic, qos, NULL);
    dds_delete_qos(qos);
    oracle_UnionSample sample;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    unsigned long n = 0;
    while (dds_time() < deadline) {
        sample._d = oracle_num;
        sample._u.num = 42;
        dds_write(wr, &sample);
        n++;
        dds_sleepfor(DDS_MSECS(100));
    }
    printf("UNION_PUB wrote=%lu\n", n);
    dds_delete(pp);
    return 0;
}
