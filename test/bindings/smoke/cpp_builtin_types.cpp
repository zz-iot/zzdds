// The built-in types through the C++ binding (DDS-XTypes 1.3 §7.6.5, Annex
// E): registered with every participant, written with the Annex E writer
// operations, read back with the typed readers. Compiled and run by
// `zig build test-bindings -Dcpp-binding=true`.

#include "builtin_types_zzdds.hpp"
#include "zzdds_c.h"

#include <cassert>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

static void sleep_ms(int ms) { std::this_thread::sleep_for(std::chrono::milliseconds(ms)); }

static uint32_t test_domain() {
    const char *base = std::getenv("ZZDDS_TEST_DOMAIN_BASE");
    return base != nullptr ? static_cast<uint32_t>(std::strtoul(base, nullptr, 10)) : 99u;
}

static DDS_DataReader reader_of(DDS_DomainParticipant dp, DDS_Topic topic) {
    DDS_Subscriber sub = DDS_DomainParticipant_create_subscriber(dp, nullptr, nullptr, 0);
    DDS_DataReaderQos qos;
    assert(DDS_Subscriber_get_default_datareader_qos(sub, &qos) == DDS_RETCODE_OK);
    qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;
    DDS_DataReader dr = DDS_Subscriber_create_datareader(sub, DDS_Topic_as_DDS_TopicDescription(topic), &qos, nullptr, 0);
    assert(dr != nullptr);
    return dr;
}

// A reliable writer, once it matches the reader.
static DDS_DataWriter writer_of(DDS_Publisher pub, DDS_Topic topic) {
    DDS_DataWriterQos qos;
    assert(DDS_Publisher_get_default_datawriter_qos(pub, &qos) == DDS_RETCODE_OK);
    qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;
    DDS_DataWriter dw = DDS_Publisher_create_datawriter(pub, topic, &qos, nullptr, 0);
    assert(dw != nullptr);
    for (int i = 0;; i++) {
        DDS_PublicationMatchedStatus status;
        assert(DDS_DataWriter_get_publication_matched_status(dw, &status) == DDS_RETCODE_OK);
        if (status.current_count > 0) return dw;
        assert(i < 500);
        sleep_ms(10);
    }
}

// Takes one sample, polling up to five seconds.
template <typename Reader, typename Sample>
static DDS_ReturnCode_t take_within(Reader& r, Sample& out) {
    uint8_t buf[256];
    size_t len = 0;
    for (int i = 0; i < 500; i++) {
        const DDS_ReturnCode_t rc = r.take(out, buf, sizeof buf, &len);
        if (rc != DDS_RETCODE_NO_DATA) return rc;
        sleep_ms(10);
    }
    return DDS_RETCODE_NO_DATA;
}

// DDS::String: the generated write, as Annex E adds nothing for it.
static void string(DDS_DomainParticipant dp, DDS_Publisher pub) {
    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "CppBuiltinString", "DDS::String", nullptr, nullptr, 0);
    assert(topic != nullptr);
    DDS::StringDataReader r(reader_of(dp, topic));
    DDS::StringDataWriter w(writer_of(pub, topic));
    ::DDS::String v;
    v.value = "hello";
    assert(w.write(v) == DDS_RETCODE_OK);
    DDS::StringDataReader::Sample s{};
    assert(take_within(r, s) == DDS_RETCODE_OK);
    assert(s.info.valid_data && s.value.value == "hello");
}

static void keyed_string(DDS_DomainParticipant dp, DDS_Publisher pub) {
    // A topic of it needs no registration.
    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "CppBuiltinKeyedString", "DDS::KeyedString", nullptr, nullptr, 0);
    assert(topic != nullptr);
    // Registered already: a repeat registration changes nothing.
    assert(DDS::KeyedStringTypeSupport::register_type(dp) == DDS_RETCODE_OK);
    DDS::KeyedStringDataReader r(reader_of(dp, topic));
    DDS::KeyedStringDataWriter w(writer_of(pub, topic));

    const DDS_InstanceHandle_t h = w.register_instance_w_key("k1");
    assert(h != DDS_HANDLE_NIL);
    assert(w.register_instance_w_key_w_timestamp("k1", DDS_Time_t{1, 0}) == h);
    assert(w.lookup_instance_w_key("k1") == h);
    assert(w.lookup_instance_w_key("absent") == DDS_HANDLE_NIL);
    std::string key;
    assert(w.get_key_value_w_key(key, h) == DDS_RETCODE_OK && key == "k1");

    assert(w.write_string_w_key("k1", "one", h) == DDS_RETCODE_OK);
    assert(w.write_string_w_key_w_timestamp("k2", "two", DDS_HANDLE_NIL, DDS_Time_t{5, 7}) == DDS_RETCODE_OK);
    // A handle that is not the key's instance.
    assert(w.write_string_w_key("k2", "wrong", h) == DDS_RETCODE_BAD_PARAMETER);
    assert(w.dispose_w_key("k1") == DDS_RETCODE_OK);
    assert(w.dispose_w_key_w_timestamp("k2", DDS_Time_t{6, 0}) == DDS_RETCODE_OK);
    assert(w.unregister_instance_w_key("k1") == DDS_RETCODE_OK);
    assert(w.unregister_instance_w_key_w_timestamp("k2", DDS_Time_t{7, 0}) == DDS_RETCODE_OK);

    const char *values[2] = {"one", "two"};
    for (int i = 0; i < 2; i++) {
        DDS::KeyedStringDataReader::Sample s{};
        assert(take_within(r, s) == DDS_RETCODE_OK);
        assert(s.info.valid_data && s.value.value == values[i]);
        if (i == 1) assert(s.info.source_timestamp.sec == 5);
    }
    for (int i = 0; i < 4; i++) {
        DDS::KeyedStringDataReader::Sample s{};
        assert(take_within(r, s) == DDS_RETCODE_OK);
        assert(!s.info.valid_data);
    }
}

static void bytes(DDS_DomainParticipant dp, DDS_Publisher pub) {
    const uint8_t data[5] = {9, 8, 7, 6, 5};
    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "CppBuiltinBytes", "DDS::Bytes", nullptr, nullptr, 0);
    DDS_Topic keyed_topic = DDS_DomainParticipant_create_topic(dp, "CppBuiltinKeyedBytes", "DDS::KeyedBytes", nullptr, nullptr, 0);
    assert(topic != nullptr && keyed_topic != nullptr);
    DDS::BytesDataReader r(reader_of(dp, topic));
    DDS::KeyedBytesDataReader kr(reader_of(dp, keyed_topic));
    DDS::BytesDataWriter w(writer_of(pub, topic));
    DDS::KeyedBytesDataWriter kw(writer_of(pub, keyed_topic));

    assert(w.write_w_bytes(data, 1, 3, DDS_HANDLE_NIL) == DDS_RETCODE_OK);
    assert(w.write_w_bytes_w_timestamp(data, 0, 0, DDS_HANDLE_NIL, DDS_Time_t{3, 0}) == DDS_RETCODE_OK);
    assert(w.write_w_bytes(data, -1, 1, DDS_HANDLE_NIL) == DDS_RETCODE_BAD_PARAMETER);
    assert(w.write_w_bytes(nullptr, 0, 1, DDS_HANDLE_NIL) == DDS_RETCODE_BAD_PARAMETER);
    assert(kw.write_bytes_w_key("k", data, 4, 1, DDS_HANDLE_NIL) == DDS_RETCODE_OK);
    assert(kw.write_bytes_w_key_w_timestamp("k", data, 0, 2, DDS_HANDLE_NIL, DDS_Time_t{4, 0}) == DDS_RETCODE_OK);
    assert(kw.lookup_instance_w_key("k") != DDS_HANDLE_NIL);

    const std::vector<uint8_t> want[2] = {{8, 7, 6}, {}};
    for (int i = 0; i < 2; i++) {
        DDS::BytesDataReader::Sample s{};
        assert(take_within(r, s) == DDS_RETCODE_OK);
        assert(s.value.value == want[i]);
        if (i == 1) assert(s.info.source_timestamp.sec == 3);
    }
    const std::vector<uint8_t> kwant[2] = {{5}, {9, 8}};
    for (int i = 0; i < 2; i++) {
        DDS::KeyedBytesDataReader::Sample s{};
        assert(take_within(kr, s) == DDS_RETCODE_OK);
        assert(s.value.key == "k" && s.value.value == kwant[i]);
    }
}

int main() {
    zzdds_DomainParticipantFactory factory = zzdds_DomainParticipantFactory_create();
    assert(factory != nullptr);
    DDS_DomainParticipantFactory dds_factory = zzdds_DomainParticipantFactory_as_DDS_DomainParticipantFactory(factory);
    DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(dds_factory, test_domain(), nullptr, nullptr, 0);
    assert(dp != nullptr);
    DDS_Publisher pub = DDS_DomainParticipant_create_publisher(dp, nullptr, nullptr, 0);
    assert(pub != nullptr);
    string(dp, pub);
    keyed_string(dp, pub);
    bytes(dp, pub);
    assert(DDS_DomainParticipant_delete_contained_entities(dp) == DDS_RETCODE_OK);
    assert(DDS_DomainParticipantFactory_delete_participant(dds_factory, dp) == DDS_RETCODE_OK);
    zzdds_DomainParticipantFactory_release(factory);
    return 0;
}
