#include "binding_smoke_zzdds.h"
#include "zidl_cdr.h"
#include "zzdds_c.h"

#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static void check(int rc) {
    assert(rc == ZIDL_CDR_OK);
}

/* The domain build.zig gives this binary, or 99 run directly. */
static uint32_t test_domain(void) {
    const char *base = getenv("ZZDDS_TEST_DOMAIN_BASE");
    return base != NULL ? (uint32_t)strtoul(base, NULL, 10) : 99u;
}

/* The payload a writer's instance keeps, as get_key_value decodes it. */
static size_t kept(DDS_DataWriter dw, DDS_InstanceHandle_t h, uint8_t *buf, size_t cap, int *key_only) {
    size_t len = 0;
    assert(zzdds_get_key_value_writer(dw, h, buf, cap, &len, key_only) == DDS_RETCODE_OK);
    return len;
}

/* A writer whose DATA_REPRESENTATION is `version` alone. The wrapper writes
 * what it offers. */
static DDS_DataWriter writer_of(DDS_Publisher pub, DDS_Topic topic, int version) {
    DDS_DataWriterQos qos;
    assert(DDS_Publisher_get_default_datawriter_qos(pub, &qos) == DDS_RETCODE_OK);
    DDS_DataRepresentationId_t id = version == ZIDL_XCDR2 ? DDS_XCDR2_DATA_REPRESENTATION : DDS_XCDR_DATA_REPRESENTATION;
    qos.data_representation.value = (DDS_DataRepresentationIdSeq){ 1, 1, &id, false };
    DDS_DataWriter dw = DDS_Publisher_create_datawriter(pub, topic, &qos, NULL, 0);
    assert(dw != NULL);
    assert(DDS_DataWriter_get_data_representation(dw) == id);
    return dw;
}

/* Mutable topics through the wrappers: XCDR1 encodes them as PL_CDR, XCDR2
 * as PL_CDR2 (XTypes 1.3 §7.4.1.2, §7.4.3.5.3), in samples and in the
 * key-only form that register_instance and dispose send. */
static void mutable_topics(DDS_Publisher pub, DDS_Topic topic, DDS_Topic keyless_topic, int version) {
    const uint8_t encap = version == ZIDL_XCDR2 ? 0x0b : 0x03;
    const uint8_t list_end[4] = { 0x02, 0x7f, 0x00, 0x00 };
    const uint8_t empty_x1[8] = { 0x00, 0x03, 0x00, 0x00, 0x02, 0x7f, 0x00, 0x00 };
    const uint8_t empty_x2[8] = { 0x00, 0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    const uint8_t *empty = version == ZIDL_XCDR2 ? empty_x2 : empty_x1;
    uint8_t buf[256];
    int key_only = -1;
    size_t len;

    BindingSmokeMutableDataWriter writer;
    BindingSmokeMutableDataWriter_init(&writer, writer_of(pub, topic, version));
    assert(writer.xcdr_version == version);

    BindingSmokeMutable key;
    memset(&key, 0, sizeof(key));
    key.id = 9u;
    DDS_InstanceHandle_t h = BindingSmokeMutableDataWriter_register_instance(&writer, &key);
    assert(h != DDS_HANDLE_NIL);
    len = kept(writer.writer, h, buf, sizeof(buf), &key_only);
    assert(key_only == 1 && buf[1] == encap);
    if (version == ZIDL_XCDR1) assert(memcmp(buf + len - 4, list_end, 4) == 0);

    /* A written instance keeps the key the type support projects from the
     * sample, which decodes the whole PL_CDR sample. */
    BindingSmokeMutable sample = key;
    sample.id = 10u;
    strcpy(sample.label, "c-mutable");
    assert(BindingSmokeMutableDataWriter_write(&writer, &sample, DDS_HANDLE_NIL) == DDS_RETCODE_OK);
    h = BindingSmokeMutableDataWriter_lookup_instance(&writer, &sample);
    assert(h != DDS_HANDLE_NIL);
    len = kept(writer.writer, h, buf, sizeof(buf), &key_only);
    assert(key_only == 1 && buf[1] == encap);
    if (version == ZIDL_XCDR1) assert(memcmp(buf + len - 4, list_end, 4) == 0);
    BindingSmokeMutable decoded;
    memset(&decoded, 0, sizeof(decoded));
    ZidlCdrReader reader;
    check(zidl_cdr_reader_init(&reader, buf, len));
    check(BindingSmokeMutable_deserialize_key(&reader, &decoded));
    assert(decoded.id == 10u);
    BindingSmokeMutable holder;
    memset(&holder, 0, sizeof(holder));
    strcpy(holder.label, "kept");
    assert(BindingSmokeMutableDataWriter_get_key_value(&writer, &holder, h) == DDS_RETCODE_OK);
    assert(holder.id == 10u && strcmp(holder.label, "kept") == 0);

    BindingSmokeMutableKeylessDataWriter keyless;
    BindingSmokeMutableKeylessDataWriter_init(&keyless, writer_of(pub, keyless_topic, version));
    assert(keyless.xcdr_version == version);
    BindingSmokeMutableKeyless none;
    memset(&none, 0, sizeof(none));
    h = BindingSmokeMutableKeylessDataWriter_register_instance(&keyless, &none);
    assert(h != DDS_HANDLE_NIL);
    len = kept(keyless.writer, h, buf, sizeof(buf), &key_only);
    assert(key_only == 1 && len == 8 && memcmp(buf, empty, 8) == 0);
}

int main(void) {
    BindingSmokeStatus sample;
    memset(&sample, 0, sizeof(sample));
    sample.id = 7u;
    sample.count = 42u;
    strcpy(sample.label, "c-smoke");

    uint8_t buffer[256];
    ZidlCdrWriter writer;
    zidl_cdr_writer_init_fixed(&writer, buffer, sizeof(buffer), ZIDL_XCDR1);
    check(zidl_cdr_write_encap(&writer));
    check(BindingSmokeStatus_serialize(&writer, &sample));

    ZidlCdrReader reader;
    check(zidl_cdr_reader_init(&reader, buffer, writer.len));
    BindingSmokeStatus decoded;
    memset(&decoded, 0, sizeof(decoded));
    check(BindingSmokeStatus_deserialize(&reader, &decoded));
    assert(decoded.id == sample.id);
    assert(decoded.count == sample.count);
    assert(strcmp(decoded.label, sample.label) == 0);

    uint8_t text[32];
    zzdds_filter_field fields[4];
    memset(fields, 0, sizeof(fields));
    fields[0].name = "label";
    fields[0].name_len = 5;
    fields[0].scratch = text;
    fields[0].scratch_len = sizeof(text);
    fields[1].name = "missing";
    fields[1].name_len = 7;
    fields[2].name = "count";
    fields[2].name_len = 5;
    fields[3] = fields[0];
    fields[3].scratch_len = 1;
    zzdds_get_fields_from_cdr_fn project = BindingSmokeStatus_get_fields_from_cdr;
    assert(project(NULL, buffer, writer.len, fields, 4));
    assert(fields[0].value.kind == ZZDDS_FILTER_KIND_STRING);
    assert(fields[0].value.s_ptr == text);
    assert(fields[0].value.s_len == sizeof("c-smoke") - 1);
    assert(memcmp(text, "c-smoke", fields[0].value.s_len) == 0);
    assert(fields[1].value.kind == ZZDDS_FILTER_KIND_MISSING);
    assert(fields[2].value.kind == ZZDDS_FILTER_KIND_U64 && fields[2].value.u == sample.count);
    assert(fields[3].value.kind == ZZDDS_FILTER_KIND_MISSING);
    assert(!project(NULL, buffer, 1, fields, 4));

    uint8_t from_struct[16];
    uint8_t from_cdr[16];
    check(BindingSmokeStatus_compute_key_hash(&sample, from_struct));
    check(BindingSmokeStatus_compute_key_hash_from_cdr(buffer, writer.len, from_cdr));
    assert(memcmp(from_struct, from_cdr, sizeof(from_struct)) == 0);

    DDS_DataWriter null_writer = NULL;
    BindingSmokeStatusDataWriter typed_writer;
    /* No writer offers nothing: it writes nothing either. */
    assert(DDS_DataWriter_get_data_representation(null_writer) == -1);
    BindingSmokeStatusDataWriter_init(&typed_writer, null_writer);
    assert(typed_writer.xcdr_version == ZIDL_XCDR1);

    DDS_DataReader null_reader = NULL;
    BindingSmokeStatusDataReader typed_reader;
    BindingSmokeStatusDataReader_init(&typed_reader, null_reader);
    assert(typed_reader.reader == NULL);

    zzdds_DomainParticipantFactory factory = zzdds_DomainParticipantFactory_create();
    assert(factory != NULL);
    DDS_DomainParticipantFactory dds_factory = zzdds_DomainParticipantFactory_as_DDS_DomainParticipantFactory(factory);
    DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(dds_factory, test_domain(), NULL, NULL, 0);
    assert(dp != NULL);
    assert(BindingSmokeMutableTypeSupport_register(dp, "BindingSmokeMutable") == DDS_RETCODE_OK);
    assert(BindingSmokeMutableKeylessTypeSupport_register(dp, "BindingSmokeMutableKeyless") == DDS_RETCODE_OK);
    DDS_Publisher pub = DDS_DomainParticipant_create_publisher(dp, NULL, NULL, 0);
    assert(pub != NULL);
    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "CSmokeMutable", "BindingSmokeMutable", NULL, NULL, 0);
    DDS_Topic keyless_topic = DDS_DomainParticipant_create_topic(dp, "CSmokeMutableKeyless", "BindingSmokeMutableKeyless", NULL, NULL, 0);
    assert(topic != NULL && keyless_topic != NULL);
    mutable_topics(pub, topic, keyless_topic, ZIDL_XCDR1);
    mutable_topics(pub, topic, keyless_topic, ZIDL_XCDR2);
    assert(DDS_DomainParticipant_delete_contained_entities(dp) == DDS_RETCODE_OK);
    assert(DDS_DomainParticipantFactory_delete_participant(dds_factory, dp) == DDS_RETCODE_OK);
    zzdds_DomainParticipantFactory_release(factory);

    return 0;
}
