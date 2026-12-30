/* The built-in types through libzzdds's C API (DDS-XTypes 1.3 §7.6.5,
 * Annex E): registered with every participant, written with the Annex E
 * writer operations, read back with the typed readers. */
#define _POSIX_C_SOURCE 199309L
#include "builtin_types_zzdds.h"
#include "zidl_cdr.h"
#include "zzdds_c.h"

#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

/* The domain build.zig gives this binary, or 99 run directly. */
static uint32_t test_domain(void) {
    const char *base = getenv("ZZDDS_TEST_DOMAIN_BASE");
    return base != NULL ? (uint32_t)strtoul(base, NULL, 10) : 99u;
}

static void pause_ms(long ms) {
#ifdef _WIN32
    Sleep((DWORD)ms);
#else
    struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
    nanosleep(&ts, NULL);
#endif
}

/* Sets `rc` to what `call`, a typed take, returns, polling up to five
 * seconds while it finds no data. */
#define TAKE_WITHIN(rc, call)                                    \
    do {                                                         \
        (rc) = DDS_RETCODE_NO_DATA;                              \
        for (int _i = 0; _i < 500 && (rc) == DDS_RETCODE_NO_DATA; _i++) { \
            (rc) = (call);                                       \
            if ((rc) == DDS_RETCODE_NO_DATA) pause_ms(10);       \
        }                                                        \
    } while (0)

/* Waits up to five seconds for `dw` to match a reader. */
static void await_match(DDS_DataWriter dw) {
    for (int i = 0;; i++) {
        DDS_PublicationMatchedStatus status;
        assert(DDS_DataWriter_get_publication_matched_status(dw, &status) == DDS_RETCODE_OK);
        if (status.current_count > 0) return;
        assert(i < 500);
        pause_ms(10);
    }
}

static DDS_DataWriter writer_of(DDS_Publisher pub, DDS_Topic topic) {
    DDS_DataWriterQos qos;
    assert(DDS_Publisher_get_default_datawriter_qos(pub, &qos) == DDS_RETCODE_OK);
    qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;
    return DDS_Publisher_create_datawriter(pub, topic, &qos, NULL, 0);
}

static DDS_DataReader reader_of(DDS_DomainParticipant dp, DDS_Topic topic) {
    DDS_Subscriber sub = DDS_DomainParticipant_create_subscriber(dp, NULL, NULL, 0);
    assert(sub != NULL);
    DDS_DataReaderQos qos;
    assert(DDS_Subscriber_get_default_datareader_qos(sub, &qos) == DDS_RETCODE_OK);
    qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;
    DDS_DataReader dr = DDS_Subscriber_create_datareader(sub, DDS_Topic_as_DDS_TopicDescription(topic), &qos, NULL, 0);
    assert(dr != NULL);
    return dr;
}

static void keyed_string(DDS_DomainParticipant dp, DDS_Publisher pub) {
    /* Registered already: a repeat registration changes nothing. */
    assert(DDS_KeyedStringTypeSupport_register(dp, NULL) == DDS_RETCODE_OK);
    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "CBuiltinKeyedString", "DDS::KeyedString", NULL, NULL, 0);
    assert(topic != NULL);
    DDS_KeyedStringDataReader r;
    DDS_KeyedStringDataReader_init(&r, reader_of(dp, topic));
    DDS_KeyedStringDataWriter w;
    DDS_KeyedStringDataWriter_init(&w, writer_of(pub, topic));
    assert(w.writer != NULL);
    await_match(w.writer);

    DDS_InstanceHandle_t h = DDS_KeyedStringDataWriter_register_instance_w_key(&w, "k1");
    assert(h != DDS_HANDLE_NIL);
    const DDS_Time_t t1 = { 1, 0 };
    assert(DDS_KeyedStringDataWriter_register_instance_w_key_w_timestamp(&w, "k1", t1) == h);
    assert(DDS_KeyedStringDataWriter_lookup_instance_w_key(&w, "k1") == h);
    assert(DDS_KeyedStringDataWriter_lookup_instance_w_key(&w, "absent") == DDS_HANDLE_NIL);
    assert(DDS_KeyedStringDataWriter_register_instance_w_key(&w, NULL) == DDS_HANDLE_NIL);
    char *key = NULL;
    assert(DDS_KeyedStringDataWriter_get_key_value_w_key(&w, &key, h) == DDS_RETCODE_OK);
    assert(key != NULL && strcmp(key, "k1") == 0);
    /* A second call replaces, and frees, the string the first returned. */
    assert(DDS_KeyedStringDataWriter_get_key_value_w_key(&w, &key, h) == DDS_RETCODE_OK);
    assert(strcmp(key, "k1") == 0);
    zidl_cdr_free_str(key);

    assert(DDS_KeyedStringDataWriter_write_string_w_key(&w, "k1", "one", h) == DDS_RETCODE_OK);
    const DDS_Time_t t5 = { 5, 7 };
    assert(DDS_KeyedStringDataWriter_write_string_w_key_w_timestamp(&w, "k2", "two", DDS_HANDLE_NIL, t5) == DDS_RETCODE_OK);
    assert(DDS_KeyedStringDataWriter_write_string_w_key(&w, "k1", NULL, h) == DDS_RETCODE_BAD_PARAMETER);
    assert(DDS_KeyedStringDataWriter_dispose_w_key(&w, "k1") == DDS_RETCODE_OK);
    const DDS_Time_t t6 = { 6, 0 };
    assert(DDS_KeyedStringDataWriter_dispose_w_key_w_timestamp(&w, "k2", t6) == DDS_RETCODE_OK);
    assert(DDS_KeyedStringDataWriter_unregister_instance_w_key(&w, "k1") == DDS_RETCODE_OK);
    const DDS_Time_t t7 = { 7, 0 };
    assert(DDS_KeyedStringDataWriter_unregister_instance_w_key_w_timestamp(&w, "k2", t7) == DDS_RETCODE_OK);
    assert(DDS_KeyedStringDataWriter_dispose_w_key(&w, NULL) == DDS_RETCODE_BAD_PARAMETER);

    /* The two samples, then the lifecycle changes, without data. */
    const char *values[2] = { "one", "two" };
    for (int i = 0; i < 2; i++) {
        DDS_KeyedString out;
        memset(&out, 0, sizeof(out));
        DDS_SampleInfo info;
        uint8_t buf[256];
        size_t len = 0;
        DDS_ReturnCode_t rc;
        TAKE_WITHIN(rc, DDS_KeyedStringDataReader_take(&r, &out, &info, buf, sizeof(buf), &len));
        assert(rc == DDS_RETCODE_OK);
        assert(info.valid_data && strcmp(out.value, values[i]) == 0);
        if (i == 1) assert(info.source_timestamp.sec == 5);
        DDS_KeyedString_free(&out);
    }
    int changes = 0;
    for (;;) {
        DDS_KeyedString out;
        memset(&out, 0, sizeof(out));
        DDS_SampleInfo info;
        uint8_t buf[256];
        size_t len = 0;
        DDS_ReturnCode_t rc;
        TAKE_WITHIN(rc, DDS_KeyedStringDataReader_take(&r, &out, &info, buf, sizeof(buf), &len));
        if (rc == DDS_RETCODE_NO_DATA) break;
        assert(rc == DDS_RETCODE_OK && !info.valid_data);
        DDS_KeyedString_free(&out);
        if (++changes == 4) break;
    }
    assert(changes == 4);
}

static void bytes(DDS_DomainParticipant dp, DDS_Publisher pub) {
    const uint8_t data[5] = { 9, 8, 7, 6, 5 };
    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "CBuiltinBytes", "DDS::Bytes", NULL, NULL, 0);
    DDS_Topic keyed_topic = DDS_DomainParticipant_create_topic(dp, "CBuiltinKeyedBytes", "DDS::KeyedBytes", NULL, NULL, 0);
    assert(topic != NULL && keyed_topic != NULL);
    DDS_BytesDataReader r;
    DDS_BytesDataReader_init(&r, reader_of(dp, topic));
    DDS_KeyedBytesDataReader kr;
    DDS_KeyedBytesDataReader_init(&kr, reader_of(dp, keyed_topic));
    DDS_BytesDataWriter w;
    DDS_BytesDataWriter_init(&w, writer_of(pub, topic));
    DDS_KeyedBytesDataWriter kw;
    DDS_KeyedBytesDataWriter_init(&kw, writer_of(pub, keyed_topic));
    assert(w.writer != NULL && kw.writer != NULL);
    await_match(w.writer);
    await_match(kw.writer);

    assert(DDS_BytesDataWriter_write_w_bytes(&w, data, 1, 3, DDS_HANDLE_NIL) == DDS_RETCODE_OK);
    const DDS_Time_t t3 = { 3, 0 };
    assert(DDS_BytesDataWriter_write_w_bytes_w_timestamp(&w, data, 0, 0, DDS_HANDLE_NIL, t3) == DDS_RETCODE_OK);
    assert(DDS_BytesDataWriter_write_w_bytes(&w, data, -1, 1, DDS_HANDLE_NIL) == DDS_RETCODE_BAD_PARAMETER);
    assert(DDS_BytesDataWriter_write_w_bytes(&w, NULL, 0, 1, DDS_HANDLE_NIL) == DDS_RETCODE_BAD_PARAMETER);
    assert(DDS_KeyedBytesDataWriter_write_bytes_w_key(&kw, "k", data, 4, 1, DDS_HANDLE_NIL) == DDS_RETCODE_OK);
    const DDS_Time_t t4 = { 4, 0 };
    assert(DDS_KeyedBytesDataWriter_write_bytes_w_key_w_timestamp(&kw, "k", data, 0, 2, DDS_HANDLE_NIL, t4) == DDS_RETCODE_OK);
    assert(DDS_KeyedBytesDataWriter_write_bytes_w_key(&kw, NULL, data, 0, 1, DDS_HANDLE_NIL) == DDS_RETCODE_BAD_PARAMETER);
    assert(DDS_KeyedBytesDataWriter_lookup_instance_w_key(&kw, "k") != DDS_HANDLE_NIL);

    const uint32_t lens[2] = { 3, 0 };
    for (int i = 0; i < 2; i++) {
        DDS_Bytes out;
        memset(&out, 0, sizeof(out));
        DDS_SampleInfo info;
        uint8_t buf[256];
        size_t len = 0;
        DDS_ReturnCode_t rc;
        TAKE_WITHIN(rc, DDS_BytesDataReader_take(&r, &out, &info, buf, sizeof(buf), &len));
        assert(rc == DDS_RETCODE_OK);
        assert(out.value._length == lens[i]);
        if (i == 0) assert(memcmp(out.value._buffer, data + 1, 3) == 0);
        else assert(info.source_timestamp.sec == 3);
        DDS_Bytes_free(&out);
    }
    const uint8_t *want[2] = { data + 4, data };
    const uint32_t klens[2] = { 1, 2 };
    for (int i = 0; i < 2; i++) {
        DDS_KeyedBytes out;
        memset(&out, 0, sizeof(out));
        DDS_SampleInfo info;
        uint8_t buf[256];
        size_t len = 0;
        DDS_ReturnCode_t rc;
        TAKE_WITHIN(rc, DDS_KeyedBytesDataReader_take(&kr, &out, &info, buf, sizeof(buf), &len));
        assert(rc == DDS_RETCODE_OK);
        assert(strcmp(out.key, "k") == 0 && out.value._length == klens[i]);
        assert(memcmp(out.value._buffer, want[i], klens[i]) == 0);
        DDS_KeyedBytes_free(&out);
    }
}

int main(void) {
    zzdds_DomainParticipantFactory factory = zzdds_DomainParticipantFactory_create();
    assert(factory != NULL);
    DDS_DomainParticipantFactory dds_factory = zzdds_DomainParticipantFactory_as_DDS_DomainParticipantFactory(factory);
    DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(dds_factory, test_domain(), NULL, NULL, 0);
    assert(dp != NULL);
    DDS_Publisher pub = DDS_DomainParticipant_create_publisher(dp, NULL, NULL, 0);
    assert(pub != NULL);
    keyed_string(dp, pub);
    bytes(dp, pub);
    assert(DDS_DomainParticipant_delete_contained_entities(dp) == DDS_RETCODE_OK);
    assert(DDS_DomainParticipantFactory_delete_participant(dds_factory, dp) == DDS_RETCODE_OK);
    zzdds_DomainParticipantFactory_release(factory);
    return 0;
}
