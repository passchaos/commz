/* Write XCDR1/XCDR2 bodies with CycloneDDS's generated type descriptors. */
#include <dds/ddsi/ddsi_cdrstream.h>
#include <stdio.h>
#include <stdlib.h>
#include "Collections.h"
#include "Maps.h"

static void save(const char *dir, const char *name, const void *data,
                 const dds_topic_descriptor_t *desc, int version) {
  for (int be = 0; be < 2; be++) {
    dds_ostream_t stream;
    dds_ostream_init(&stream, 0, (uint32_t)version);
    if (!dds_stream_write_with_byte_order(&stream, data, desc->m_ops,
        be ? DDSRT_BOSEL_BE : DDSRT_BOSEL_LE)) exit(1);
    char path[1024];
    snprintf(path, sizeof(path), "%s/cyclone_%s.v%d.%s.bin", dir, name,
             version, be ? "be" : "le");
    FILE *out = fopen(path, "wb");
    if (!out || fwrite(stream.m_buffer, 1, stream.m_index, out) != stream.m_index) exit(1);
    if (fclose(out)) exit(1);
    dds_ostream_fini(&stream);
  }
}

int main(int argc, char **argv) {
  if (argc != 2) return 1;
  int32_t ints[] = {1, -2, 3};
  uint64_t wide[] = {0x1122334455667788ULL, 0x9988776655443322ULL};
  char *text[] = {"one", "xy"};
  collections_Cell cells[] = {{7, "cell"}, {9, "x"}};
  collections_Color colors[] = {collections_RED, collections_BLUE};
  dds_sequence_long nested[] = {{3, 3, ints, false}, {0, 0, NULL, false}};
  collections_Pair pairs[] = {{10, 11}, {12, 13}};
  collections_Sequences value = {
    {3, 3, ints, false}, {2, 2, wide, false}, {2, 2, text, false},
    {2, 2, cells, false}, {2, 2, colors, false}, {2, 2, nested, false},
    {2, 2, pairs, false}, 99
  };
  collections_Sequences empty = {0};
  empty.tail = 99;
  for (int version = 1; version <= 2; version++) {
    save(argv[1], "sequences", &value, &collections_Sequences_desc, version);
    save(argv[1], "empty", &empty, &collections_Sequences_desc, version);
  }
  /* The two generated layouts contain identical fields, but distinct wire
     extensibility. Copy by field to avoid relying on C type aliasing. */
  collections_MutableSequences mut = {
    value.ints, value.wide, value.text, value.cells, value.colors,
    value.nested, value.pairs, value.tail
  };
  collections_MutableSequences mut_empty = {0};
  mut_empty.tail = 99;
  save(argv[1], "mutable", &mut, &collections_MutableSequences_desc, 2);
  save(argv[1], "mutable_empty", &mut_empty, &collections_MutableSequences_desc, 2);
  collections_StringPrimitiveEntry primitive_entries[] = {{"alpha", 1}, {"beta", 2}};
  collections_StringSequenceEntry sequence_entries[] = {
    {"alpha", {2, 2, wide, false}}, {"beta", {0, 0, NULL, false}}
  };
  collections_StringPrimitiveMap primitive_map = {{2, 2, primitive_entries, false}};
  collections_StringSequenceMap sequence_map = {{2, 2, sequence_entries, false}};
  for (int version = 1; version <= 2; version++) {
    save(argv[1], "map_string_primitive", &primitive_map, &collections_StringPrimitiveMap_desc, version);
    save(argv[1], "map_string_sequence", &sequence_map, &collections_StringSequenceMap_desc, version);
  }
  return 0;
}
