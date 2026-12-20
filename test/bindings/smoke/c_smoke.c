#include "binding_smoke_zzdds.h"
#include "zidl_cdr.h"

#include <assert.h>
#include <stdint.h>
#include <string.h>

static void check(int rc) {
    assert(rc == ZIDL_CDR_OK);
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
    BindingSmokeStatusDataWriter_init(&typed_writer, null_writer, ZIDL_XCDR1);
    assert(typed_writer.xcdr_version == ZIDL_XCDR1);

    DDS_DataReader null_reader = NULL;
    BindingSmokeStatusDataReader typed_reader;
    BindingSmokeStatusDataReader_init(&typed_reader, null_reader);
    assert(typed_reader.reader == NULL);

    return 0;
}
