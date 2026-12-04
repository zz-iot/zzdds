// cpp/shmem-payloads -- subscriber. C++ port of c/shmem-payloads/src/subscriber.c;
// see that file's header comment for the modes (default, --late, --hold K,
// --outlive), the frame check and the required stdout markers. Any failure
// path prints a line starting "FAIL:" and exits nonzero.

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
constexpr int LATE_MIN = 10;
constexpr int BATCH = 64;
constexpr int RECEIVE_TIMEOUT_MS = 60000;
constexpr int HOLD_TIMEOUT_MS = 120000;
constexpr int POLL_PERIOD_MS = 20;

enum class Mode { normal, late, hold, outlive };

template <typename Reader>
int reader_matched(const Reader &dr) {
    ::DDS::SubscriptionMatchedStatus status{};
    return dr->get_subscription_matched_status(status) == ::DDS::RETCODE_OK ? status.current_count : -1;
}

struct Frames {
    std::vector<uint8_t> pattern;
    int count;
    std::vector<bool> seen;
    int seen_n = 0;
    int last_seq = -1;

    explicit Frames(int n) : pattern(FRAME_BYTES + 251), count(n), seen(static_cast<size_t>(n), false) {
        for (size_t i = 0; i < pattern.size(); i++) pattern[i] = static_cast<uint8_t>(i % 251);
    }

    // Exits unless `frame` is its seq's frame, byte for byte.
    void check(const PayloadFrame &frame) const {
        if (frame.seq < 0 || frame.seq >= count) {
            std::fprintf(stderr, "FAIL: unexpected seq=%d\n", frame.seq);
            std::exit(1);
        }
        if (frame.data.size() != FRAME_BYTES) {
            std::fprintf(stderr, "FAIL: seq=%d is %zu bytes, not %u\n", frame.seq, frame.data.size(), FRAME_BYTES);
            std::exit(1);
        }
        if (std::memcmp(frame.data.data(), pattern.data() + frame.seq % 251, FRAME_BYTES) != 0) {
            std::fprintf(stderr, "FAIL: seq=%d differs from its pattern\n", frame.seq);
            std::exit(1);
        }
    }

    void add(int seq) {
        last_seq = seq;
        if (seen[static_cast<size_t>(seq)]) return;
        seen[static_cast<size_t>(seq)] = true;
        seen_n++;
        std::printf("Subscriber: received seq=%d intact.\n", seq);
        std::fflush(stdout);
    }

    void reset() {
        seen.assign(seen.size(), false);
        seen_n = 0;
    }

    // Checks every frame not yet read (with `take`, every frame, taken).
    void poll(PayloadFrameDataReader &reader, bool take) {
        std::vector<PayloadFrame> values(BATCH);
        std::vector<DDS_SampleInfo> infos(BATCH);
        const uint32_t ss = take ? DDS_ANY_SAMPLE_STATE : DDS_NOT_READ_SAMPLE_STATE;
        int n = take ? reader.take_n(values.data(), infos.data(), BATCH, ss, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE)
                     : reader.read_n(values.data(), infos.data(), BATCH, ss, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE);
        for (int i = 0; i < n; i++) {
            if (!infos[static_cast<size_t>(i)].valid_data) continue;
            check(values[static_cast<size_t>(i)]);
            add(values[static_cast<size_t>(i)].seq);
        }
    }
};

} // namespace

int main(int argc, char **argv) {
    uint32_t domain_id = 0;
    int count = 20, hold = 5;
    bool best_effort = false;
    Mode mode = Mode::normal;
    for (int i = 1; i < argc; i++) {
        if ((std::strcmp(argv[i], "-d") == 0 || std::strcmp(argv[i], "--domain") == 0) && i + 1 < argc) domain_id = static_cast<uint32_t>(std::strtoul(argv[++i], nullptr, 10));
        else if (std::strcmp(argv[i], "-n") == 0 && i + 1 < argc) count = std::atoi(argv[++i]);
        else if (std::strcmp(argv[i], "-b") == 0) best_effort = true;
        else if (std::strcmp(argv[i], "--late") == 0) mode = Mode::late;
        else if (std::strcmp(argv[i], "--hold") == 0 && i + 1 < argc) {
            mode = Mode::hold;
            hold = std::atoi(argv[++i]);
        } else if (std::strcmp(argv[i], "--outlive") == 0) mode = Mode::outlive;
    }
    Frames frames(count);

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
    auto sub = dp->create_subscriber(::DDS::SubscriberQos::default_value(), nullptr, 0);
    if (!sub) {
        std::fprintf(stderr, "FAIL: create_subscriber() failed\n");
        return 1;
    }
    auto dr_qos = ::DDS::DataReaderQos::default_value();
    dr_qos.reliability.kind = best_effort ? ::DDS::ReliabilityQosPolicyKind::BEST_EFFORT_RELIABILITY_QOS : ::DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = ::DDS::HistoryQosPolicyKind::KEEP_ALL_HISTORY_QOS;
    auto ztopic = std::static_pointer_cast<::zzdds::TopicImpl>(topic);
    auto dr = sub->create_datareader(ztopic->as_topic_description(), dr_qos, nullptr, 0);
    if (!dr) {
        std::fprintf(stderr, "FAIL: create_datareader() failed\n");
        return 1;
    }
    std::printf("Create reader for topic: PayloadFrame\n");
    std::printf("Subscriber: ready.\n");
    std::fflush(stdout);
    PayloadFrameDataReader reader(dr->native_handle());

    const int want = mode == Mode::late ? LATE_MIN : mode == Mode::hold ? hold : count;
    const bool take = mode == Mode::normal || mode == Mode::late;
    for (int waited_ms = 0; frames.seen_n < want || (mode == Mode::late && frames.last_seq != count - 1); waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= RECEIVE_TIMEOUT_MS) {
            std::fprintf(stderr, "FAIL: received %d/%d frames within %ds (matched: %d)\n", frames.seen_n, want, RECEIVE_TIMEOUT_MS / 1000, reader_matched(dr));
            return 1;
        }
        frames.poll(reader, take);
        sleep_ms(POLL_PERIOD_MS);
    }

    if (mode == Mode::hold) {
        std::printf("Subscriber: holding %d frames.\n", frames.seen_n);
        std::fflush(stdout);
        sleep_ms(HOLD_TIMEOUT_MS);
        std::fprintf(stderr, "FAIL: not killed within %ds\n", HOLD_TIMEOUT_MS / 1000);
        return 1;
    }
    if (mode == Mode::outlive) {
        std::printf("Subscriber: holding %d frames.\n", frames.seen_n);
        std::fflush(stdout);
        // Its participant's lease expires: unmatched, while this reader still
        // holds its frames in the dead writer's segment.
        for (int waited_ms = 0; reader_matched(dr) != 0; waited_ms += POLL_PERIOD_MS) {
            if (waited_ms >= RECEIVE_TIMEOUT_MS) {
                std::fprintf(stderr, "FAIL: the writer was still matched after %ds\n", RECEIVE_TIMEOUT_MS / 1000);
                return 1;
            }
            sleep_ms(POLL_PERIOD_MS);
        }
        std::printf("Subscriber: the writer is gone.\n");
        std::fflush(stdout);
        const int held = frames.seen_n;
        frames.reset();
        frames.poll(reader, true);
        if (frames.seen_n != held) {
            std::fprintf(stderr, "FAIL: took %d of the %d frames held\n", frames.seen_n, held);
            return 1;
        }
        std::printf("Subscriber: took %d frames intact after the writer died.\n", frames.seen_n);
        std::fflush(stdout);
    }

    std::printf("Subscriber: done.\n");
    std::fflush(stdout);
    return 0;
}
