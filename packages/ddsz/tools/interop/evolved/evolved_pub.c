// CycloneDDS publisher for the appendable type-evolution fixture. Compile
// with -DHAS_SECOND for the V2 type (writes `second`), without it for V1.
#include <stdio.h>
#include <stdlib.h>
#include <dds/dds.h>
#include "Evolved.h"

int main(int argc, char **argv) {
    dds_domainid_t domain = argc > 1 ? (dds_domainid_t)atoi(argv[1]) : 0;
    int seconds = argc > 2 ? atoi(argv[2]) : 5;

    dds_entity_t pp = dds_create_participant(domain, NULL, NULL);
    dds_entity_t topic = dds_create_topic(pp, &demo_Evolved_desc, "ddsz/evolved", NULL, NULL);
    dds_qos_t *qos = dds_create_qos();
    dds_qset_reliability(qos, DDS_RELIABILITY_RELIABLE, DDS_SECS(1));
    dds_qset_history(qos, DDS_HISTORY_KEEP_LAST, 32);
    dds_data_representation_id_t rep = DDS_DATA_REPRESENTATION_XCDR2;
    dds_qset_data_representation(qos, 1, &rep);
    dds_entity_t wr = dds_create_writer(pp, topic, qos, NULL);
    dds_delete_qos(qos);

    demo_Evolved sample;
    sample.first = 7;
#ifdef HAS_SECOND
    sample.second = 11;
#endif
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    unsigned long n = 0;
    while (dds_time() < deadline) {
        dds_write(wr, &sample);
        n++;
        dds_sleepfor(DDS_MSECS(100));
    }
    printf("EVOLVED_PUB wrote=%lu matched=%ld\n", n, (long) dds_get_matched_subscriptions(wr, NULL, 0));
    dds_delete(pp);
    return 0;
}
