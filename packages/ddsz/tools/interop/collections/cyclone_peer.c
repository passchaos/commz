#include <dds/dds.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "Collections.h"
#ifdef DDSZ_MUTABLE
typedef collections_MutableSequences Sample;
#define DESCRIPTOR collections_MutableSequences_desc
#define TOPIC "ddsz/collections_mutable"
#else
typedef collections_Sequences Sample;
#define DESCRIPTOR collections_Sequences_desc
#define TOPIC "ddsz/collections"
#endif

static int valid(const Sample *v) {
    if (v->tail != 99) return 0;
    if (!v->ints._length) return !v->wide._length && !v->text._length && !v->cells._length && !v->colors._length && !v->nested._length && !v->pairs._length;
    return v->ints._length == 3 && v->ints._buffer[0] == 1 && v->ints._buffer[1] == -2 && v->ints._buffer[2] == 3 &&
        v->wide._length == 2 && v->wide._buffer[0] == 0x1122334455667788ULL && v->wide._buffer[1] == 0x9988776655443322ULL &&
        v->text._length == 2 && !strcmp(v->text._buffer[0], "one") && !strcmp(v->text._buffer[1], "xy") &&
        v->cells._length == 2 && v->cells._buffer[0].value == 7 && v->cells._buffer[1].value == 9 && !strcmp(v->cells._buffer[0].label, "cell") && !strcmp(v->cells._buffer[1].label, "x") &&
        v->colors._length == 2 && v->colors._buffer[0] == collections_RED && v->colors._buffer[1] == collections_BLUE &&
        v->nested._length == 2 && v->nested._buffer[0]._length == 3 && v->nested._buffer[0]._buffer[1] == -2 && v->nested._buffer[1]._length == 0 &&
        v->pairs._length == 2 && v->pairs._buffer[0][0] == 10 && v->pairs._buffer[0][1] == 11 && v->pairs._buffer[1][0] == 12 && v->pairs._buffer[1][1] == 13;
}

int main(int argc, char **argv) {
    const int pub = argc > 1 && !strcmp(argv[1], "pub");
    const int seconds = argc > 2 ? atoi(argv[2]) : 5;
    const dds_domainid_t domain = argc > 3 ? (dds_domainid_t)atoi(argv[3]) : 0;
    dds_entity_t participant = dds_create_participant(domain, NULL, NULL);
    if (participant < 0) { fprintf(stderr, "participant failed: %d\n", participant); return 1; }
    dds_entity_t topic = dds_create_topic(participant, &DESCRIPTOR, TOPIC, NULL, NULL);
    if (topic < 0) { fprintf(stderr, "topic failed: %d\n", topic); return 1; }
    dds_qos_t *qos = dds_create_qos();
    dds_qset_reliability(qos, DDS_RELIABILITY_RELIABLE, DDS_SECS(1));
    dds_qset_history(qos, DDS_HISTORY_KEEP_LAST, 32);
    dds_data_representation_id_t rep = DDS_DATA_REPRESENTATION_XCDR2;
    dds_qset_data_representation(qos, 1, &rep);
    dds_qset_type_consistency(qos, DDS_TYPE_CONSISTENCY_DISALLOW_TYPE_COERCION, false, false, false, false, true);
    dds_entity_t endpoint = pub ? dds_create_writer(participant, topic, qos, NULL) : dds_create_reader(participant, topic, qos, NULL);
    dds_delete_qos(qos);
    if (endpoint < 0) { fprintf(stderr, "endpoint failed: %d\n", endpoint); return 1; }
    int32_t ints[] = {1, -2, 3};
    uint64_t wide[] = {0x1122334455667788ULL, 0x9988776655443322ULL};
    char *text[] = {"one", "xy"};
    collections_Cell cells[] = {{7, "cell"}, {9, "x"}};
    collections_Color colors[] = {collections_RED, collections_BLUE};
    dds_sequence_long nested[] = {{3, 3, ints, false}, {0, 0, NULL, false}};
    collections_Pair pairs[] = {{10, 11}, {12, 13}};
    Sample sample = {{3, 3, ints, false}, {2, 2, wide, false}, {2, 2, text, false}, {2, 2, cells, false}, {2, 2, colors, false}, {2, 2, nested, false}, {2, 2, pairs, false}, 99};
    Sample empty = {0}; empty.tail = 99;
    unsigned count = 0, empty_count = 0, wrong = 0;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        if (pub) {
            dds_return_t result = dds_write(endpoint, (count & 1) ? &empty : &sample);
            if (result < 0) { fprintf(stderr, "write failed: %d\n", result); return 1; }
            count++;
            dds_sleepfor(DDS_MSECS(100));
        } else {
            void *values[1] = {NULL};
            dds_sample_info_t info[1];
            dds_return_t n = dds_take(endpoint, values, info, 1, 1);
            if (n < 0) return 1;
            if (n) {
                if (info[0].valid_data) {
                    Sample *value = values[0];
                    if (!valid(value)) wrong++;
                    else { count++; if (!value->ints._length) empty_count++; }
                }
                if (dds_return_loan(endpoint, values, n) < 0) return 1;
            } else dds_sleepfor(DDS_MSECS(2));
        }
    }
    printf("COLLECTIONS_%s count=%u empty=%u wrong=%u\n", pub ? "PUB" : "SUB", count, empty_count, wrong);
    dds_delete(participant);
    return pub || (wrong == 0 && empty_count > 0 && count > empty_count) ? 0 : 1;
}
