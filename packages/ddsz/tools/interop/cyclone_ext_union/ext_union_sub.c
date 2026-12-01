#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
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
    dds_entity_t rd = dds_create_reader(pp, topic, qos, NULL);
    dds_delete_qos(qos);
    if (rd < 0) { fprintf(stderr, "create reader: %s\n", dds_strretcode(rd)); return 1; }

    unsigned long received = 0, wrong = 0, last = 0;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        void *samples[8] = {0};
        dds_sample_info_t infos[8];
        dds_return_t n = dds_take(rd, samples, infos, 8, 8);
        for (dds_return_t i = 0; i < n; i++) {
            if (!infos[i].valid_data) continue;
            ddsz_interop_ExtUnionSample *s = (ddsz_interop_ExtUnionSample *) samples[i];
            int ok;
            if (s->seq % 2 == 0) {
                ok = s->f._d == 1 && s->f._u.one == (int32_t)s->seq &&
                     s->a._d == 1 && s->a._u.one == (int32_t)(s->seq + 1);
            } else {
                ok = s->f._d == 99 && fabs(s->f._u.other - (double)s->seq * 0.5) < 1e-9 &&
                     s->a._d == 99 && s->a._u.other != NULL && strcmp(s->a._u.other, "x") == 0;
            }
            if (ok) received++; else wrong++;
            last = s->seq;
        }
        dds_return_loan(rd, samples, n);
        dds_sleepfor(DDS_MSECS(10));
    }
    dds_return_t matched = dds_get_matched_publications(rd, NULL, 0);
    if (matched < 0) matched = 0;
    printf("EXT_UNION_SUB received=%lu wrong=%lu last=%lu matched=%ld\n", received, wrong, last, (long)matched);
    fflush(stdout);
    dds_delete(pp);
    return 0;
}
