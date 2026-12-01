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
    dds_entity_t rd = dds_create_reader(pp, topic, qos, NULL);
    dds_delete_qos(qos);
    unsigned long count = 0, wrong = 0, last = 0;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        void *samples[8] = {0};
        dds_sample_info_t infos[8];
        dds_return_t n = dds_take(rd, samples, infos, 8, 8);
        for (dds_return_t i = 0; i < n; i++) {
            if (!infos[i].valid_data) continue;
            oracle_UnionSample *s = (oracle_UnionSample *) samples[i];
            if (s->_d == oracle_num) { count++; last = s->_u.num; }
            else wrong++;
        }
        dds_sleepfor(DDS_MSECS(10));
    }
    printf("UNION_SUB received=%lu last=%lu wrong=%lu matched=%ld\n", count, last, wrong,
        (long) dds_get_matched_publications(rd, NULL, 0));
    dds_delete(pp);
    return 0;
}
