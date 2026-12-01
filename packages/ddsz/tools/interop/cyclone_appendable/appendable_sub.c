#include <stdio.h>
#include <stdlib.h>
#include <dds/dds.h>
#include "AppendableSample.h"

int main(int argc, char **argv) {
    const char *topic_name = argc > 1 ? argv[1] : "ddsz/appendable";
    int seconds = argc > 2 ? atoi(argv[2]) : 5;
    dds_domainid_t domain = argc > 3 ? (dds_domainid_t)atoi(argv[3]) : 0;
    dds_entity_t pp = dds_create_participant(domain, NULL, NULL);
    dds_entity_t topic = dds_create_topic(pp, &oracle_AppendableSample_desc, topic_name, NULL, NULL);
    dds_qos_t *qos = dds_create_qos();
    dds_qset_reliability(qos, DDS_RELIABILITY_RELIABLE, DDS_SECS(1));
    dds_data_representation_id_t rep = DDS_DATA_REPRESENTATION_XCDR2;
    dds_qset_data_representation(qos, 1, &rep);
    dds_entity_t rd = dds_create_reader(pp, topic, qos, NULL);
    dds_delete_qos(qos);
    unsigned long count = 0, wrong = 0, last_id = 0, last_value = 0;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        void *samples[8] = {0};
        dds_sample_info_t infos[8];
        dds_return_t n = dds_take(rd, samples, infos, 8, 8);
        for (dds_return_t i = 0; i < n; i++) {
            if (!infos[i].valid_data) continue;
            oracle_AppendableSample *s = (oracle_AppendableSample *) samples[i];
            if (s->value != s->id + 1) wrong++;
            else count++;
            last_id = s->id;
            last_value = s->value;
        }
        dds_sleepfor(DDS_MSECS(10));
    }
    printf("APPENDABLE_SUB received=%lu wrong=%lu last_id=%lu last_value=%lu matched=%ld\n",
        count, wrong, last_id, last_value, (long) dds_get_matched_publications(rd, NULL, 0));
    dds_delete(pp);
    return 0;
}
