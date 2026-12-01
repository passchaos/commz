// CycloneDDS publisher for the `@autoid(HASH)` mutable fixture. Member ids
// come from XTypes hashid(MD5(name)), so a matching ddsz type must use the
// same ids in its PL_CDR2 EMHEADERs.
#include <stdio.h>
#include <stdlib.h>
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
    dds_entity_t wr = dds_create_writer(pp, topic, qos, NULL);
    dds_delete_qos(qos);
    if (wr < 0) { dds_delete(pp); return 1; }

    demo_Hashed sample;
    sample.first = 42;
    sample.second = "hashed";
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    unsigned long n = 0;
    while (dds_time() < deadline) {
        if (dds_write(wr, &sample) < 0) { dds_delete(pp); return 1; }
        n++;
        dds_sleepfor(DDS_MSECS(100));
    }
    printf("AUTOID_PUB wrote=%lu\n", n);
    dds_delete(pp);
    return 0;
}
