/* Oracle harness: Cyclone DDS 0.10.5 security exchange serialization.
 * Produces byte-exact vectors for the participant generic message
 * (handshake/key-exchange envelope) and KeyMaterial_AES_GCM_GMAC. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <dds/features.h>
#include <dds/ddsi/ddsi_security_msg.h>
#include <dds/security/core/dds_security_serialize.h>

static void hexdump(const char *label, const unsigned char *p, size_t n) {
  printf("%s =", label);
  for (size_t i = 0; i < n; i++) printf(" %02x", p[i]);
  printf("\n");
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  ddsi_guid_t src, dstp, rmid_src;
  memset(&src, 0, sizeof src);
  memset(&dstp, 0, sizeof dstp);
  memset(&rmid_src, 0, sizeof rmid_src);
  for (int i = 0; i < 12; i++) {
    src.prefix.s[i] = (unsigned char)(0x10 + i);
    dstp.prefix.s[i] = (unsigned char)(0x20 + i);
    rmid_src.prefix.s[i] = (unsigned char)(0x30 + i);
  }
  src.entityid.u = 0x00000102;
  dstp.entityid.u = 0x00000003;
  rmid_src.entityid.u = 0x00000102;

  dds_property_t props[2];
  props[0].propagate = 1; props[0].name = "dds.sec.auth.identity"; props[0].value = "certificate";
  props[1].propagate = 1; props[1].name = "dds.sec.auth.identity_algorithm"; props[1].value = "RSASSA-PSS-SHA256";
  dds_propertyseq_t pseq = { 2, props };
  unsigned char bin1[3] = { 0xde, 0xad, 0xbe };
  dds_binaryproperty_t bprops[1];
  bprops[0].propagate = 1; bprops[0].name = "challenge"; bprops[0].value.length = 3; bprops[0].value.value = bin1;
  dds_binarypropertyseq_t bseq = { 1, bprops };

  nn_dataholder_t holders[2];
  memset(holders, 0, sizeof holders);
  holders[0].class_id = "DDS:Auth:PKI-DH:1.0+Req";
  holders[0].properties = pseq;
  holders[0].binary_properties = bseq;
  holders[1].class_id = "DDS:Auth:PKI-DH:1.0+Req";
  nn_dataholderseq_t mdata = { 2, holders };

  nn_message_identity_t rmid = { rmid_src, 7 };
  nn_participant_generic_message_t msg;
  nn_participant_generic_message_init(&msg, &src, 42, &dstp, NULL, NULL, "dds.sec.auth", &mdata, &rmid);

  unsigned char *data = NULL;
  size_t len = 0;
  int ret = nn_participant_generic_message_serialize(&msg, &data, &len);
  printf("generic_serialize_ret = %d\n", ret);
  hexdump("generic_msg", data, len);

  /* Deserialize the produced buffer and verify the fields round-trip. */
  nn_participant_generic_message_t msg2;
  memset(&msg2, 0, sizeof msg2);
  ret = nn_participant_generic_message_deseralize(&msg2, data, len, false);
  printf("generic_deserialize_ret = %d\n", ret);
  printf("roundtrip class_id = %s, holders = %u, props = %u, bprops = %u, seq = %lld, rel_seq = %lld\n",
         msg2.message_class_id ? msg2.message_class_id : "(null)",
         msg2.message_data.n,
         msg2.message_data.n ? msg2.message_data.tags[0].properties.n : 0,
         msg2.message_data.n ? msg2.message_data.tags[0].binary_properties.n : 0,
         (long long)msg2.message_identity.sequence_number,
         (long long)msg2.related_message_identity.sequence_number);
  printf("holder0 class_id = %s, prop0 = %s=%s, bprop0 = %s len=%u\n",
         msg2.message_data.tags[0].class_id,
         msg2.message_data.tags[0].properties.props[0].name,
         msg2.message_data.tags[0].properties.props[0].value,
         msg2.message_data.tags[0].binary_properties.props[0].name,
         msg2.message_data.tags[0].binary_properties.props[0].value.length);

  /* KeyMaterial_AES_GCM_GMAC */
  unsigned char salt[16], skey[16], rkey[16];
  for (int i = 0; i < 16; i++) { salt[i] = (unsigned char)(0x40 + i); skey[i] = (unsigned char)(0x50 + i); rkey[i] = (unsigned char)(0x60 + i); }
  DDS_Security_KeyMaterial_AES_GCM_GMAC km;
  memset(&km, 0, sizeof km);
  km.transformation_kind[0] = 0; km.transformation_kind[1] = 0; km.transformation_kind[2] = 0; km.transformation_kind[3] = 2;
  km.master_salt._length = 16; km.master_salt._buffer = salt; km.master_salt._maximum = 16;
  km.sender_key_id[0] = 0x11; km.sender_key_id[1] = 0x22; km.sender_key_id[2] = 0x33; km.sender_key_id[3] = 0x44;
  km.master_sender_key._length = 16; km.master_sender_key._buffer = skey; km.master_sender_key._maximum = 16;
  km.receiver_specific_key_id[0] = 0; km.receiver_specific_key_id[1] = 0; km.receiver_specific_key_id[2] = 0; km.receiver_specific_key_id[3] = 0;
  km.master_receiver_specific_key._length = 16; km.master_receiver_specific_key._buffer = rkey; km.master_receiver_specific_key._maximum = 16;

  DDS_Security_Serializer ser = DDS_Security_Serializer_new(1024, 1024);
  DDS_Security_Serialize_KeyMaterial_AES_GCM_GMAC(ser, &km);
  unsigned char *kbuf = NULL;
  size_t klen = 0;
  DDS_Security_Serializer_buffer(ser, &kbuf, &klen);
  hexdump("key_material", kbuf, klen);
  DDS_Security_Serializer_free(ser);

  DDS_Security_Deserializer dser = DDS_Security_Deserializer_new(kbuf, klen);
  DDS_Security_KeyMaterial_AES_GCM_GMAC km2;
  memset(&km2, 0, sizeof km2);
  int dret = DDS_Security_Deserialize_KeyMaterial_AES_GCM_GMAC(dser, &km2);
  printf("key_material_deserialize_ret = %d, salt_len = %u, skey_len = %u, rkey_len = %u, kind = %u%u%u%u\n",
         dret, km2.master_salt._length, km2.master_sender_key._length, km2.master_receiver_specific_key._length,
         km2.transformation_kind[0], km2.transformation_kind[1], km2.transformation_kind[2], km2.transformation_kind[3]);
  DDS_Security_Deserializer_free(dser);
  return 0;
}
