// CycloneDDS subscriber for the `@autoid(HASH)` mutable fixture.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dds/dds.h>
#include "Hashed.h"

int main(int argc, char **argv) {
    const char *topic_name = argc > 1 ? argv[1] : "ddsz/autoid";
    int seconds = argc > 2 ? atoi(argv[2]) : 5;
    dds_domainid_t domain = argc > 3 ? (dds_domainid_t)atoi(argv[3]) : 0;

    dds_entity_t pp = dds_create_participant(domain, NULL, NULL);
    if (pp < 0) return 1;
    dds_entity_t topic = dds_create_topic(pp, &demo_Hashed_desc, topic_name, NULL, NULL);
    if (topic < 0) { dds_delete(pp); return 1; }
    dds_qos_t *qos = dds_create_qos();
    dds_qset_reliability(qos, DDS_RELIABILITY_RELIABLE, DDS_SECS(1));
    dds_qset_history(qos, DDS_HISTORY_KEEP_LAST, 32);
    dds_data_representation_id_t rep = DDS_DATA_REPRESENTATION_XCDR2;
    dds_qset_data_representation(qos, 1, &rep);
    dds_qset_type_consistency(qos, DDS_TYPE_CONSISTENCY_DISALLOW_TYPE_COERCION,
                              false, false, false, false, true);
    dds_entity_t rd = dds_create_reader(pp, topic, qos, NULL);
    dds_delete_qos(qos);
    if (rd < 0) { dds_delete(pp); return 1; }

    long got = 0, wrong = 0;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        void *samples[1] = { 0 };
        dds_sample_info_t infos[1];
        dds_return_t n = dds_take(rd, samples, infos, 1, 1);
        if (n > 0) {
            if (infos[0].valid_data) {
                demo_Hashed *sample = (demo_Hashed *) samples[0];
                got++;
                if (sample->first != 42 || sample->second == NULL ||
                    strcmp(sample->second, "hashed") != 0) {
                    wrong++;
                }
            }
            dds_return_loan(rd, samples, n);
        } else {
            if (n < 0) { dds_delete(pp); return 1; }
            dds_sleepfor(DDS_MSECS(2));
        }
    }
    printf("AUTOID_SUB got=%ld wrong=%ld\n", got, wrong);
    dds_delete(pp);
    return got > 0 && wrong == 0 ? 0 : 1;
}
