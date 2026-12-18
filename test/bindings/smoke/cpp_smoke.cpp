#include "binding_smoke_zzdds.hpp"
#include "zidl_cdr.h"

#include <cassert>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>

static void check(int rc) {
    assert(rc == ZIDL_CDR_OK);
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

    uint8_t from_struct[16];
    uint8_t from_cdr[16];
    check(BindingSmokeStatus_compute_key_hash(&sample, from_struct));
    check(BindingSmokeStatus_compute_key_hash_from_cdr(buffer, writer.len, from_cdr));
    assert(std::memcmp(from_struct, from_cdr, sizeof(from_struct)) == 0);

    DDS_DataWriter null_writer{};
    BindingSmokeStatusDataWriter typed_writer(null_writer, ZIDL_XCDR1);
    (void)typed_writer;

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

    return 0;
}
