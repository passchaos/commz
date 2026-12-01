/* Oracle harness: Cyclone DDS 0.10.5 ParticipantBuiltinTopicData
 * parameter-list serialization (SPDP identity token carrier). */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <dds/features.h>
#include <dds/security/dds_security_api.h>
#include <dds/security/core/dds_security_serialize.h>

static void hexdump(const char *label, const unsigned char *p, size_t n) {
  printf("%s =", label);
  for (size_t i = 0; i < n; i++) printf(" %02x", p[i]);
  printf("\n");
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  unsigned char user_data[3] = { 1, 2, 3 };
  unsigned char identity_ca[4] = { 0xca, 0xfe, 0xba, 0xbe };
  unsigned char perm_bytes[2] = { 0x55, 0x66 };

  DDS_Security_Property_t identity_props[2];
  identity_props[0].name = "dds.sec.auth.identity";
  identity_props[0].value = "identity-certificate";
  identity_props[1].name = "dds.sec.auth.identity_algorithm";
  identity_props[1].value = "RSASSA-PSS-SHA256";
  DDS_Security_PropertySeq identity_pseq = { 2, 2, identity_props };

  DDS_Security_BinaryProperty_t identity_bprops[1];
  identity_bprops[0].name = "dds.sec.auth.identity_ca";
  identity_bprops[0].value._length = 4;
  identity_bprops[0].value._maximum = 4;
  identity_bprops[0].value._buffer = identity_ca;
  DDS_Security_BinaryPropertySeq identity_bseq = { 1, 1, identity_bprops };

  DDS_Security_Property_t perm_props[1];
  perm_props[0].name = "dds.sec.perm.permissions";
  perm_props[0].value = "permissions-document";
  DDS_Security_PropertySeq perm_pseq = { 1, 1, perm_props };
  DDS_Security_BinaryPropertySeq empty_bseq = { 0, 0, NULL };

  DDS_Security_Property_t qos_props[1];
  qos_props[0].name = "dds.sec.attr.test";
  qos_props[0].value = "value";
  DDS_Security_PropertySeq qos_pseq = { 1, 1, qos_props };
  DDS_Security_BinaryProperty_t qos_bprops[1];
  qos_bprops[0].name = "dds.sec.attr.binary";
  qos_bprops[0].value._length = 2;
  qos_bprops[0].value._maximum = 2;
  qos_bprops[0].value._buffer = perm_bytes;
  DDS_Security_BinaryPropertySeq qos_bseq = { 1, 1, qos_bprops };

  DDS_Security_ParticipantBuiltinTopicData data;
  memset(&data, 0, sizeof data);
  data.key[0] = 0x11223344;
  data.key[1] = 0x55667788;
  data.key[2] = 0x99aabbcc;
  data.user_data.value._length = 3;
  data.user_data.value._maximum = 3;
  data.user_data.value._buffer = user_data;
  data.identity_token.class_id = "DDS:Auth:PKI-DH:1.0+AuthReq";
  data.identity_token.properties = identity_pseq;
  data.identity_token.binary_properties = identity_bseq;
  data.permissions_token.class_id = "DDS:Perm:1.0+Permissions";
  data.permissions_token.properties = perm_pseq;
  data.permissions_token.binary_properties = empty_bseq;
  data.property.value = qos_pseq;
  data.property.binary_value = qos_bseq;
  data.security_info.participant_security_attributes = 0x0000000f;
  data.security_info.plugin_participant_security_attributes = 0x00000003;

  DDS_Security_Serializer ser = DDS_Security_Serializer_new(4096, 4096);
  DDS_Security_Serialize_ParticipantBuiltinTopicData(ser, &data);
  unsigned char *buf = NULL;
  size_t len = 0;
  DDS_Security_Serializer_buffer(ser, &buf, &len);
  hexdump("participant_data", buf, len);
  DDS_Security_Serializer_free(ser);

  DDS_Security_Deserializer dser = DDS_Security_Deserializer_new(buf, len);
  DDS_Security_ParticipantBuiltinTopicData out;
  memset(&out, 0, sizeof out);
  DDS_Security_SecurityException ex;
  memset(&ex, 0, sizeof ex);
  int ret = DDS_Security_Deserialize_ParticipantBuiltinTopicData(dser, &out, &ex);
  printf("deserialize_ret = %d\n", ret);
  printf("key = %08x %08x %08x, user_data_len = %u\n",
         out.key[0], out.key[1], out.key[2], out.user_data.value._length);
  printf("identity class = %s, props = %u, bprops = %u\n",
         out.identity_token.class_id ? out.identity_token.class_id : "(null)",
         out.identity_token.properties._length,
         out.identity_token.binary_properties._length);
  printf("permissions class = %s, props = %u\n",
         out.permissions_token.class_id ? out.permissions_token.class_id : "(null)",
         out.permissions_token.properties._length);
  printf("property props = %u, bprops = %u, security = %08x %08x\n",
         out.property.value._length, out.property.binary_value._length,
         out.security_info.participant_security_attributes,
         out.security_info.plugin_participant_security_attributes);
  DDS_Security_Deserializer_free(dser);
  return 0;
}
