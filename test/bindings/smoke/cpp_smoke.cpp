#include "binding_smoke_zzdds.hpp"
#include "zidl_cdr.h"
#include "zzdds_c.h"

#include <cassert>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>

static void check(int rc) {
    assert(rc == ZIDL_CDR_OK);
}

// The domain build.zig gives this binary, or 99 run directly.
static uint32_t test_domain() {
    const char *base = std::getenv("ZZDDS_TEST_DOMAIN_BASE");
    return base != nullptr ? static_cast<uint32_t>(std::strtoul(base, nullptr, 10)) : 99u;
}

// The key a writer's instance keeps, as get_key_value decodes it.
static size_t kept(DDS_DataWriter dw, DDS_InstanceHandle_t h, uint8_t *buf, size_t cap, int *key_only) {
    size_t len = 0;
    assert(zzdds_get_key_value_writer(dw, h, buf, cap, &len, key_only) == DDS_RETCODE_OK);
    return len;
}

// A writer whose DATA_REPRESENTATION is `version` alone. The wrapper writes
// what it offers.
static DDS_DataWriter writer_of(DDS_Publisher pub, DDS_Topic topic, int version) {
    DDS_DataWriterQos qos;
    assert(DDS_Publisher_get_default_datawriter_qos(pub, &qos) == DDS_RETCODE_OK);
    DDS_DataRepresentationId_t id = version == ZIDL_XCDR2 ? DDS_XCDR2_DATA_REPRESENTATION : DDS_XCDR_DATA_REPRESENTATION;
    qos.data_representation.value = DDS_DataRepresentationIdSeq{1, 1, &id, false};
    DDS_DataWriter dw = DDS_Publisher_create_datawriter(pub, topic, &qos, nullptr, 0);
    assert(dw != nullptr);
    return dw;
}

// Mutable topics through the wrappers: XCDR1 encodes them as PL_CDR, XCDR2 as
// PL_CDR2 (XTypes 1.3 §7.4.1.2, §7.4.3.5.3), in the key-only form that
// register_instance sends and in the key a written instance keeps, which the
// type support projects from the whole sample.
static void mutable_topics(DDS_Publisher pub, DDS_Topic topic, DDS_Topic keyless_topic, int version) {
    const uint8_t encap = version == ZIDL_XCDR2 ? 0x0b : 0x03;
    const uint8_t list_end[4] = { 0x02, 0x7f, 0x00, 0x00 };
    const uint8_t empty_x1[8] = { 0x00, 0x03, 0x00, 0x00, 0x02, 0x7f, 0x00, 0x00 };
    const uint8_t empty_x2[8] = { 0x00, 0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    const uint8_t *empty = version == ZIDL_XCDR2 ? empty_x2 : empty_x1;
    uint8_t buf[256];
    int key_only = -1;

    DDS_DataWriter dw = writer_of(pub, topic, version);
    BindingSmokeMutableDataWriter writer(dw);
    assert(writer.xcdr_version() == version);
    BindingSmokeMutable key{};
    key.id = 9u;
    DDS_InstanceHandle_t h = writer.register_instance(key);
    assert(h != DDS_HANDLE_NIL);
    size_t len = kept(dw, h, buf, sizeof(buf), &key_only);
    assert(key_only == 1 && buf[1] == encap);
    if (version == ZIDL_XCDR1) assert(std::memcmp(buf + len - 4, list_end, 4) == 0);

    BindingSmokeMutable sample{};
    sample.id = 10u;
    sample.label = "cpp-mutable";
    assert(writer.write(sample) == DDS_RETCODE_OK);
    h = writer.lookup_instance(sample);
    assert(h != DDS_HANDLE_NIL);
    len = kept(dw, h, buf, sizeof(buf), &key_only);
    assert(key_only == 1 && buf[1] == encap);
    BindingSmokeMutable holder{};
    holder.label = "kept";
    assert(writer.get_key_value(holder, h) == DDS_RETCODE_OK);
    assert(holder.id == 10u && holder.label == "kept");

    DDS_DataWriter kdw = writer_of(pub, keyless_topic, version);
    BindingSmokeMutableKeylessDataWriter keyless(kdw);
    assert(keyless.xcdr_version() == version);
    h = keyless.register_instance(BindingSmokeMutableKeyless{});
    assert(h != DDS_HANDLE_NIL);
    len = kept(kdw, h, buf, sizeof(buf), &key_only);
    assert(key_only == 1 && len == 8 && std::memcmp(buf, empty, 8) == 0);
}

int main() {
    BindingSmokeStatus sample{};
    sample.id = 7u;
    sample.count = 42u;
    sample.label = "cpp-smoke";

    uint8_t buffer[256];
    ZidlCdrWriter writer;
    zidl_cdr_writer_init_fixed(&writer, buffer, sizeof(buffer), ZIDL_XCDR1);
    check(zidl_cdr_write_encap(&writer));
    check(BindingSmokeStatus_serialize(&writer, &sample));

    ZidlCdrReader reader;
    check(zidl_cdr_reader_init(&reader, buffer, writer.len));
    BindingSmokeStatus decoded{};
    check(BindingSmokeStatus_deserialize(&reader, &decoded));
    assert(decoded.id == sample.id);
    assert(decoded.count == sample.count);
    assert(decoded.label == sample.label);

    zzdds_filter_value field{};
    uint8_t scratch[32];
    assert(BindingSmokeStatus_get_field_from_cdr(buffer, writer.len, "count", 5, &field, scratch, sizeof(scratch)));
    assert(field.kind == ZZDDS_FILTER_KIND_U64 && field.u == sample.count);
    assert(BindingSmokeStatus_get_field_from_cdr(buffer, writer.len, "label", 5, &field, scratch, sizeof(scratch)));
    assert(field.kind == ZZDDS_FILTER_KIND_STRING && field.s_len == sample.label.size());
    assert(std::memcmp(field.s_ptr, sample.label.data(), field.s_len) == 0);
    assert(!BindingSmokeStatus_get_field_from_cdr(buffer, writer.len, "label", 5, &field, scratch, 1));
    assert(!BindingSmokeStatus_get_field_from_cdr(buffer, writer.len, "missing", 7, &field, scratch, sizeof(scratch)));
    assert(!BindingSmokeStatus_get_field_from_cdr(buffer, 1, "id", 2, &field, scratch, sizeof(scratch)));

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
    assert(fields[0].value.s_len == sizeof("cpp-smoke") - 1);
    assert(memcmp(text, "cpp-smoke", fields[0].value.s_len) == 0);
    assert(fields[1].value.kind == ZZDDS_FILTER_KIND_MISSING);
    assert(fields[2].value.kind == ZZDDS_FILTER_KIND_U64 && fields[2].value.u == sample.count);
    assert(fields[3].value.kind == ZZDDS_FILTER_KIND_MISSING);
    assert(!project(NULL, buffer, 1, fields, 4));

    uint8_t from_struct[16];
    uint8_t from_cdr[16];
    check(BindingSmokeStatus_compute_key_hash(&sample, from_struct));
    check(BindingSmokeStatus_compute_key_hash_from_cdr(buffer, writer.len, from_cdr));
    assert(std::memcmp(from_struct, from_cdr, sizeof(from_struct)) == 0);

    DDS_DataWriter null_writer{};
    BindingSmokeStatusDataWriter typed_writer(null_writer);
    assert(typed_writer.xcdr_version() == ZIDL_XCDR1);

    DDS_DataReader null_reader{};
    BindingSmokeStatusDataReader typed_reader(null_reader);
    (void)typed_reader;

    std::shared_ptr<DDS::DomainParticipant> no_participant;
    assert(BindingSmokeStatusTypeSupport::register_type(no_participant) == DDS_RETCODE_BAD_PARAMETER);

    BindingSmokeStatusDataWriter object_writer(std::shared_ptr<DDS::DataWriter>{});
    assert(object_writer.write(sample) == DDS_RETCODE_BAD_PARAMETER);
    BindingSmokeStatusDataReader object_reader(std::shared_ptr<DDS::DataReader>{});
    BindingSmokeStatusDataReader::Sample absent{};
    assert(object_reader.take(absent, nullptr, 0, nullptr) == DDS_RETCODE_BAD_PARAMETER);

    zzdds_DomainParticipantFactory factory = zzdds_DomainParticipantFactory_create();
    assert(factory != nullptr);
    DDS_DomainParticipantFactory dds_factory = zzdds_DomainParticipantFactory_as_DDS_DomainParticipantFactory(factory);
    DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(dds_factory, test_domain(), nullptr, nullptr, 0);
    assert(dp != nullptr);
    assert(BindingSmokeMutableTypeSupport::register_type(dp, "BindingSmokeMutable") == DDS_RETCODE_OK);
    assert(BindingSmokeMutableKeylessTypeSupport::register_type(dp, "BindingSmokeMutableKeyless") == DDS_RETCODE_OK);
    DDS_Publisher pub = DDS_DomainParticipant_create_publisher(dp, nullptr, nullptr, 0);
    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "CppSmokeMutable", "BindingSmokeMutable", nullptr, nullptr, 0);
    DDS_Topic keyless_topic = DDS_DomainParticipant_create_topic(dp, "CppSmokeMutableKeyless", "BindingSmokeMutableKeyless", nullptr, nullptr, 0);
    assert(pub != nullptr && topic != nullptr && keyless_topic != nullptr);
    mutable_topics(pub, topic, keyless_topic, ZIDL_XCDR1);
    mutable_topics(pub, topic, keyless_topic, ZIDL_XCDR2);
    assert(DDS_DomainParticipant_delete_contained_entities(dp) == DDS_RETCODE_OK);
    assert(DDS_DomainParticipantFactory_delete_participant(dds_factory, dp) == DDS_RETCODE_OK);
    zzdds_DomainParticipantFactory_release(factory);

    return 0;
}
