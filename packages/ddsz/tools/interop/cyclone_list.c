#include "dds/dds.h"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <string.h>

int main(int argc, char** argv) {
    int domain = argc > 1 ? atoi(argv[1]) : 0;
    dds_entity_t pp = dds_create_participant(domain, NULL, NULL);
    if (pp < 0) { fprintf(stderr, "create participant: %s\n", dds_strretcode(pp)); return 1; }
    dds_entity_t rd = dds_create_reader(pp, DDS_BUILTIN_TOPIC_DCPSPARTICIPANT, NULL, NULL);
    if (rd < 0) { fprintf(stderr, "create reader: %s\n", dds_strretcode(rd)); return 1; }
    printf("cyclone participant created, listening...\n");
    fflush(stdout);
    for (int i = 0; i < 40; i++) {
        void *samples[16] = {0};
        dds_sample_info_t infos[16];
        int n = dds_take(rd, samples, infos, 16, 16);
        if (n < 0) { fprintf(stderr, "take: %s\n", dds_strretcode(n)); break; }
        for (int j = 0; j < n; j++) {
            if (!infos[j].valid_data) continue;
            dds_builtintopic_participant_t *p = (dds_builtintopic_participant_t *) samples[j];
            printf("participant key=");
            for (int k = 0; k < 16; k++) printf("%02x", p->key.v[k]);
            printf("\n");
            fflush(stdout);
        }
        dds_return_loan(rd, samples, n);
        usleep(200000);
    }
    dds_delete(pp);
    return 0;
}
