// cpp/shmem-payloads -- publisher. C++ port of c/shmem-payloads/src/publisher.c;
// see that file's header comment for the scenario, the frame pattern, the
// options (-d, -n, --period-ms, -b, --hang) and the required stdout markers.
// Any failure path prints a line starting "FAIL:" and exits nonzero.

#include "payload_frame.hpp"
#include "zzdds_cpp.hpp"
#include "dcps_impl.hpp"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <vector>
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
static void sleep_ms(int ms) { Sleep((DWORD)ms); }
#else
#include <unistd.h>
static void sleep_ms(int ms) { usleep((useconds_t)ms * 1000); }
#endif

namespace {

constexpr uint32_t FRAME_BYTES = 256u * 1024u;
constexpr int MATCH_TIMEOUT_MS = 30000;
constexpr int SETTLE_MS = 1000;
constexpr int DRAIN_TIMEOUT_MS = 60000;
constexpr int HANG_TIMEOUT_MS = 120000;
constexpr int POLL_PERIOD_MS = 20;

template <typename Writer>
int writer_matched(const Writer &dw) {
    ::DDS::PublicationMatchedStatus status{};
    return dw->get_publication_matched_status(status) == ::DDS::RETCODE_OK ? status.current_count : -1;
}

} // namespace

int main(int argc, char **argv) {
    uint32_t domain_id = 0;
    int count = 20, period_ms = 20;
    bool best_effort = false, hang = false;
    for (int i = 1; i < argc; i++) {
        if ((std::strcmp(argv[i], "-d") == 0 || std::strcmp(argv[i], "--domain") == 0) && i + 1 < argc) domain_id = static_cast<uint32_t>(std::strtoul(argv[++i], nullptr, 10));
        else if (std::strcmp(argv[i], "-n") == 0 && i + 1 < argc) count = std::atoi(argv[++i]);
        else if (std::strcmp(argv[i], "--period-ms") == 0 && i + 1 < argc) period_ms = std::atoi(argv[++i]);
        else if (std::strcmp(argv[i], "-b") == 0) best_effort = true;
        else if (std::strcmp(argv[i], "--hang") == 0) hang = true;
    }

    // PayloadFrame seq is FRAME_BYTES of this, from seq % 251 on.
    std::vector<uint8_t> pattern(FRAME_BYTES + 251);
    for (size_t i = 0; i < pattern.size(); i++) pattern[i] = static_cast<uint8_t>(i % 251);

    auto factory = zzdds::DomainParticipantFactory::create();
    if (!factory) {
        std::fprintf(stderr, "FAIL: createFactory() failed\n");
        return 1;
    }
    auto dp = factory->create_participant(domain_id, ::DDS::DomainParticipantQos::default_value(), nullptr, 0);
    if (!dp) {
        std::fprintf(stderr, "FAIL: create_participant() failed on domain %u\n", domain_id);
        return 1;
    }
    if (PayloadFrameTypeSupport::register_type(dp->native_handle()) != 0) {
        std::fprintf(stderr, "FAIL: register_type failed\n");
        return 1;
    }
    auto topic = dp->create_topic("PayloadFrame", "PayloadFrame", ::DDS::TopicQos::default_value(), nullptr, 0);
    if (!topic) {
        std::fprintf(stderr, "FAIL: create_topic() failed\n");
        return 1;
    }
    auto pub = dp->create_publisher(::DDS::PublisherQos::default_value(), nullptr, 0);
    if (!pub) {
        std::fprintf(stderr, "FAIL: create_publisher() failed\n");
        return 1;
    }

    auto dw_qos = ::DDS::DataWriterQos::default_value();
    dw_qos.reliability.kind = best_effort ? ::DDS::ReliabilityQosPolicyKind::BEST_EFFORT_RELIABILITY_QOS : ::DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = ::DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    auto dw = pub->create_datawriter(topic, dw_qos, nullptr, 0);
    if (!dw) {
        std::fprintf(stderr, "FAIL: create_datawriter() failed\n");
        return 1;
    }
    std::printf("Create writer for topic: PayloadFrame\n");
    std::fflush(stdout);
    PayloadFrameDataWriter writer(dw->native_handle());

    for (int waited_ms = 0; writer_matched(dw) < 1; waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= MATCH_TIMEOUT_MS) {
            std::fprintf(stderr, "FAIL: no reader matched within %ds\n", MATCH_TIMEOUT_MS / 1000);
            return 1;
        }
        sleep_ms(POLL_PERIOD_MS);
    }
    sleep_ms(SETTLE_MS);

    for (int seq = 0; seq < count; seq++) {
        PayloadFrame frame{};
        frame.seq = seq;
        const uint8_t *start = pattern.data() + seq % 251;
        frame.data.assign(start, start + FRAME_BYTES);
        if (writer.write(frame) != ::DDS::RETCODE_OK) {
            std::fprintf(stderr, "FAIL: write() failed at seq=%d\n", seq);
            return 1;
        }
        std::printf("Publisher: wrote seq=%d\n", seq);
        std::fflush(stdout);
        if (period_ms > 0) sleep_ms(period_ms);
    }

    if (hang) {
        std::printf("Publisher: wrote all; waiting to be killed.\n");
        std::fflush(stdout);
        sleep_ms(HANG_TIMEOUT_MS);
        std::fprintf(stderr, "FAIL: not killed within %ds\n", HANG_TIMEOUT_MS / 1000);
        return 1;
    }

    for (int waited_ms = 0; writer_matched(dw) != 0; waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= DRAIN_TIMEOUT_MS) {
            std::fprintf(stderr, "FAIL: readers did not leave within %ds (matched: %d)\n", DRAIN_TIMEOUT_MS / 1000, writer_matched(dw));
            return 1;
        }
        sleep_ms(POLL_PERIOD_MS);
    }
    std::printf("Publisher: done.\n");
    std::fflush(stdout);
    return 0;
}
