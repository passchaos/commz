/* Generate unpadded XCDR2 bodies using CycloneDDS's own stream writer. */
#include <dds/ddsi/ddsi_cdrstream.h>
#include <stdio.h>
#include <stdlib.h>
#include "Hashed.h"
#include "Ids.h"

static void save(const char *dir, const char *name, const void *data,
                 const dds_topic_descriptor_t *desc) {
  for (int be = 0; be < 2; be++) {
    dds_ostream_t stream;
    dds_ostream_init(&stream, 0, 2);
    const uint32_t *end = dds_stream_write_with_byte_order(
        &stream, data, desc->m_ops,
        be ? DDSRT_BOSEL_BE : DDSRT_BOSEL_LE);
    if (!end) exit(1);
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s.%s.bin", dir, name, be ? "be" : "le");
    FILE *out = fopen(path, "wb");
    if (!out || fwrite(stream.m_buffer, 1, stream.m_index, out) != stream.m_index)
      exit(1);
    if (fclose(out)) exit(1);
    dds_ostream_fini(&stream);
  }
}

int main(int argc, char **argv) {
  if (argc != 2) return 1;
  demo_Hashed hashed = {42, "hashed"};
  demo_Envelope envelope = {{42, "x"}, {{7, "ab"}, {9, "abc"}}, 99};
  ids_Mixed mixed = {42, 43, "hashed"};
  ids_Reordered reordered = {"hashed", 42};
  ids_HashedUnion u = {1, {.first = 42}};
  save(argv[1], "hashed", &hashed, &demo_Hashed_desc);
  save(argv[1], "envelope", &envelope, &demo_Envelope_desc);
  save(argv[1], "mixed", &mixed, &ids_Mixed_desc);
  save(argv[1], "reordered", &reordered, &ids_Reordered_desc);
  save(argv[1], "union", &u, &ids_HashedUnion_desc);
  return 0;
}
