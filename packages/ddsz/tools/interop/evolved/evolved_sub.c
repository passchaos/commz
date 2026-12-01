// CycloneDDS subscriber for the appendable type-evolution fixture. Compile
// with -DHAS_SECOND for the V2 type (reads `second`), without it for V1.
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
    dds_entity_t rd = dds_create_reader(pp, topic, qos, NULL);
    dds_delete_qos(qos);

    long got = 0, wrong = 0, last_second = -1;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        void *samples[1] = { 0 };
        dds_sample_info_t infos[1];
        dds_return_t n = dds_take(rd, samples, infos, 1, 1);
        if (n > 0) {
            if (infos[0].valid_data) {
                demo_Evolved *sample = (demo_Evolved *) samples[0];
                got++;
                if (sample->first != 7) wrong++;
#ifdef HAS_SECOND
                last_second = sample->second;
#endif
            }
            dds_return_loan(rd, samples, n);
        } else {
            dds_sleepfor(DDS_MSECS(2));
        }
    }
    printf("EVOLVED_SUB got=%ld wrong=%ld second=%ld matched=%ld\n",
           got, wrong, last_second, (long) dds_get_matched_publications(rd, NULL, 0));
    dds_delete(pp);
    return 0;
}
