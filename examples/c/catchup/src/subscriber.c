/*
 * c/catchup -- subscriber (the late joiner). Direct C port of
 * zig/catchup/subscriber.zig; see docs/design/catchup-reference-app.md at
 * the repo root for the full spec. Starts after the publisher has already
 * written its full historical batch (enforced by the harness, not this
 * app). Immediately after creating the reader, calls
 * wait_for_historical_data() -- the API this whole example exists to
 * exercise -- before taking anything, then takes and confirms the full
 * historical batch, then attaches a listener for the live samples.
 *
 * Required stdout markers (see the spec doc): "Create topic:", "Create
 * reader for topic:", "Subscriber: wait_for_historical_data() returned",
 * "HISTORICAL BATCH COMPLETE (10 samples)", "LIVE SAMPLE seq_num=",
 * "Subscriber: observed historical batch then live batch correctly." Any
 * failure path prints a line starting "FAIL:" and exits nonzero.
 */
#include "catchup_sample_zzdds.h"
#include "zzdds_c.h"

/* atomic_bool/atomic_int's inter-thread guarantees matter here: these
 * fields are written from a DDS listener callback (a different thread)
 * than main()'s polling loop. <stdatomic.h> needs a compiler flag on
 * MSVC this repo's example CMakeLists don't set (error C1189: "C atomic
 * support is not enabled") -- rather than chase that flag, or weaken this
 * to a plain volatile flag (drops the actual cross-thread memory-ordering
 * guarantee, not just the type -- flagged in PR review, see git history),
 * use Win32's Interlocked* intrinsics directly on Windows, real C11
 * atomics elsewhere. atomic_init() sites stay plain assignments on both
 * platforms -- they run before the listener thread exists, and the C
 * standard's own atomic_init() is itself non-atomic, meant exactly for
 * that pre-concurrency case. */
#ifdef _WIN32
#include <windows.h>
typedef volatile LONG portable_atomic_t;
static void patomic_store(portable_atomic_t *a, int v) { InterlockedExchange(a, v); }
static int patomic_load(portable_atomic_t *a) { return InterlockedExchangeAdd(a, 0); }
#else
#include <stdatomic.h>
typedef atomic_int portable_atomic_t;
static void patomic_store(portable_atomic_t *a, int v) { atomic_store(a, v); }
static int patomic_load(portable_atomic_t *a) { return atomic_load(a); }
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
static void sleep_ms(int ms) { Sleep((DWORD)ms); }
#else
#include <unistd.h>
static void sleep_ms(int ms) { usleep((useconds_t)ms * 1000); }
#endif

#define HISTORICAL_COUNT 10
#define LIVE_COUNT 5
#define HISTORICAL_WAIT_TIMEOUT_S 10
#define RECEIVE_TIMEOUT_MS 30000
#define POLL_PERIOD_MS 20
#define SHORTFALL_RECHECK_MS 2000

typedef struct {
    HistoryEventDataReader *reader;
    portable_atomic_t historical_received[10];
    portable_atomic_t live_received[5];
    portable_atomic_t historical_confirmed;
    portable_atomic_t all_done;
} SubState;

/* Pure readiness check -- does NOT store all_done itself. Callers decide
 * when it's safe to actually commit the flag (see on_data_available's
 * deferred-store comment: main() deletes the reader as soon as it observes
 * all_done, so storing it while still inside a take loop would let
 * delete_datareader() race that same invocation's next take() call). */
static bool ready_to_finish(SubState *state) {
    if (!patomic_load(&state->historical_confirmed)) return false;
    for (int i = 0; i < LIVE_COUNT; i++) {
        if (!patomic_load(&state->live_received[i])) return false;
    }
    return true;
}

/* Takes every sample available now, recording each, and returns whether
 * this call saw the last live sample the subscriber was waiting for. Run
 * by main() to drain the historical batch before any listener is attached,
 * then by on_data_available for the live batch. */
static bool take_available(SubState *state) {
    bool became_done = false;

    for (;;) {
        HistoryEvent value;
        DDS_SampleInfo info;
        memset(&value, 0, sizeof(value));
        memset(&info, 0, sizeof(info));
        uint8_t buf[512];
        size_t cdr_len = 0;

        int rc = HistoryEventDataReader_take(state->reader, &value, &info, buf, sizeof(buf), &cdr_len);
        if (rc == DDS_RETCODE_NO_DATA) break;
        if (rc != DDS_RETCODE_OK) {
            fprintf(stderr, "FAIL: take() CDR error (rc=%d)\n", rc);
            exit(1);
        }
        if (!info.valid_data) continue;

        int32_t seq_num = value.seq_num;
        if (seq_num >= 0 && seq_num < HISTORICAL_COUNT) {
            patomic_store(&state->historical_received[seq_num], true);
        } else if (seq_num >= HISTORICAL_COUNT && seq_num < HISTORICAL_COUNT + LIVE_COUNT) {
            printf("LIVE SAMPLE seq_num=%d\n", seq_num);
            patomic_store(&state->live_received[seq_num - HISTORICAL_COUNT], true);
            if (!patomic_load(&state->all_done) && !became_done && ready_to_finish(state)) {
                became_done = true;
            }
        } else {
            fprintf(stderr, "FAIL: unexpected seq_num=%d\n", seq_num);
            exit(1);
        }
    }

    return became_done;
}

static int count_historical(SubState *state) {
    int n = 0;
    for (int i = 0; i < HISTORICAL_COUNT; i++) {
        if (patomic_load(&state->historical_received[i])) n++;
    }
    return n;
}

/* Polls until a writer matches `dr`, for up to HISTORICAL_WAIT_TIMEOUT_S.
 * Returns 1 once one has, 0 if none did. */
static int wait_for_match(DDS_DataReader dr) {
    for (int waited_ms = 0; waited_ms < HISTORICAL_WAIT_TIMEOUT_S * 1000; waited_ms += POLL_PERIOD_MS) {
        DDS_SubscriptionMatchedStatus matched;
        memset(&matched, 0, sizeof(matched));
        if (DDS_DataReader_get_subscription_matched_status(dr, &matched) == DDS_RETCODE_OK && matched.current_count > 0) return 1;
        sleep_ms(POLL_PERIOD_MS);
    }
    return 0;
}

/* After a historical shortfall: prints what the reader reports, then keeps
 * taking for SHORTFALL_RECHECK_MS. Samples that turn up late mean the wait
 * returned too early; lost ones mean the writer never sent them. */
static void report_shortfall(SubState *state, DDS_DataReader dr) {
    DDS_SubscriptionMatchedStatus matched;
    DDS_SampleLostStatus lost;
    DDS_SampleRejectedStatus rejected;
    memset(&matched, 0, sizeof(matched));
    memset(&lost, 0, sizeof(lost));
    memset(&rejected, 0, sizeof(rejected));
    DDS_DataReader_get_subscription_matched_status(dr, &matched);
    DDS_DataReader_get_sample_lost_status(dr, &lost);
    DDS_DataReader_get_sample_rejected_status(dr, &rejected);
    fprintf(stderr, "DIAG: matched current=%d total=%d, lost=%d, rejected=%d\n",
            matched.current_count, matched.total_count, lost.total_count, rejected.total_count);
    int before = count_historical(state);
    for (int waited_ms = 0; waited_ms < SHORTFALL_RECHECK_MS && count_historical(state) < HISTORICAL_COUNT; waited_ms += POLL_PERIOD_MS) {
        sleep_ms(POLL_PERIOD_MS);
        take_available(state);
    }
    fprintf(stderr, "DIAG: %d more historical samples arrived after the wait returned\n", count_historical(state) - before);
}

static void on_data_available(DDS_DataReader the_reader, void *listener_data) {
    (void)the_reader;
    SubState *state = (SubState *)listener_data;
    /* main() can also independently decide it's done (see the
     * ready_to_finish() call right after set_listener() below) and call
     * delete_datareader() while this invocation is still draining. That's
     * still fine: zzdds's core EntityQuiesce mechanism (not anything in
     * this file) guarantees a delete_datareader() racing an in-flight
     * take() call is memory-safe -- the racing take() either completes
     * normally (started before teardown) or cleanly sees "no data"
     * (started after), never a crash or use-after-free. */
    if (take_available(state)) {
        patomic_store(&state->all_done, true);
    }
}

static uint32_t parse_domain(int argc, char **argv) {
    for (int i = 1; i < argc - 1; i++) {
        if (strcmp(argv[i], "-d") == 0 || strcmp(argv[i], "--domain") == 0) {
            return (uint32_t)strtoul(argv[i + 1], NULL, 10);
        }
    }
    return 0;
}

int main(int argc, char **argv) {
    uint32_t domain_id = parse_domain(argc, argv);

    zzdds_DomainParticipantFactory factory = zzdds_DomainParticipantFactory_create();
    if (factory == NULL) {
        fprintf(stderr, "FAIL: createFactory() failed\n");
        return 1;
    }
    DDS_DomainParticipantFactory dds_factory = zzdds_DomainParticipantFactory_as_DDS_DomainParticipantFactory(factory);

    DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(dds_factory, domain_id, NULL, NULL, 0);
    if (!dp) {
        fprintf(stderr, "FAIL: create_participant() failed on domain %u\n", domain_id);
        return 1;
    }

    if (HistoryEventTypeSupport_register(dp, "HistoryEvent") != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: register_type_support failed\n");
        return 1;
    }

    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "HistoryEvent", "HistoryEvent", NULL, NULL, 0);
    if (!topic) {
        fprintf(stderr, "FAIL: create_topic() failed\n");
        return 1;
    }
    printf("Create topic: HistoryEvent\n");

    DDS_Subscriber sub = DDS_DomainParticipant_create_subscriber(dp, NULL, NULL, 0);
    if (!sub) {
        fprintf(stderr, "FAIL: create_subscriber() failed\n");
        return 1;
    }

    DDS_DataReaderQos dr_qos;
    DDS_Subscriber_get_default_datareader_qos(sub, &dr_qos);
    dr_qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    dr_qos.durability.kind = DDS_DurabilityQosPolicyKind_TRANSIENT_LOCAL_DURABILITY_QOS;
    dr_qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;

    SubState state;
    memset(&state, 0, sizeof(state));
    for (int i = 0; i < HISTORICAL_COUNT; i++) state.historical_received[i] = false;
    for (int i = 0; i < LIVE_COUNT; i++) state.live_received[i] = false;
    state.historical_confirmed = false;
    state.all_done = false;

    /* Create with no listener attached: the historical batch is taken
     * below, on this thread, after wait_for_historical_data() returns. A
     * listener attached now would take it on a zzdds receive thread
     * instead, and wait_for_historical_data() waits for the samples to
     * reach the reader, not for a listener to have taken them. */
    DDS_TopicDescription topic_desc = zzdds_topic_as_description(topic);
    DDS_DataReader dr = DDS_Subscriber_create_datareader(sub, topic_desc, &dr_qos, NULL, 0);
    if (!dr) {
        fprintf(stderr, "FAIL: create_datareader() failed\n");
        return 1;
    }
    printf("Create reader for topic: HistoryEvent\n");

    HistoryEventDataReader reader;
    HistoryEventDataReader_init(&reader, dr);
    state.reader = &reader;

    /* wait_for_historical_data() waits for the writers matched when it is
     * called, and with none returns OK at once: wait for the publisher's
     * writer to match first. */
    if (!wait_for_match(dr)) {
        fprintf(stderr, "FAIL: no writer matched within %d s\n", HISTORICAL_WAIT_TIMEOUT_S);
        return 1;
    }

    /* The API this whole example exists to exercise: block until the
     * TRANSIENT_LOCAL historical replay has actually landed, before
     * taking anything. */
    DDS_Duration_t max_wait;
    max_wait.sec = HISTORICAL_WAIT_TIMEOUT_S;
    max_wait.nanosec = 0;
    DDS_ReturnCode_t rc = DDS_DataReader_wait_for_historical_data(dr, &max_wait);
    if (rc != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: wait_for_historical_data() returned %d\n", rc);
        return 1;
    }
    printf("Subscriber: wait_for_historical_data() returned\n");

    /* Confirm the real guarantee, not just the return code: every
     * historical sample must be in the reader by now. */
    take_available(&state);
    int historical_count = count_historical(&state);
    if (historical_count != HISTORICAL_COUNT) {
        fprintf(stderr, "FAIL: wait_for_historical_data() returned OK but only %d/%d historical samples were actually received\n", historical_count, HISTORICAL_COUNT);
        report_shortfall(&state, dr);
        return 1;
    }
    printf("HISTORICAL BATCH COMPLETE (%d samples)\n", HISTORICAL_COUNT);
    patomic_store(&state.historical_confirmed, true);

    /* The live batch arrives through the listener. A sample that arrived
     * since the take above is delivered by set_listener() itself. */
    DDS_DataReaderListener listener;
    memset(&listener, 0, sizeof(listener));
    listener.listener_data = &state;
    listener.on_data_available = on_data_available;
    if (DDS_DataReader_set_listener(dr, &listener, DDS_DATA_AVAILABLE_STATUS) != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: set_listener() failed\n");
        return 1;
    }
    if (ready_to_finish(&state)) {
        patomic_store(&state.all_done, true);
    }

    for (int waited_ms = 0; !patomic_load(&state.all_done); waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= RECEIVE_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: did not observe the full live batch within %ds\n", RECEIVE_TIMEOUT_MS / 1000);
            return 1;
        }
        sleep_ms(POLL_PERIOD_MS);
    }

    DDS_Subscriber_delete_datareader(sub, dr);

    printf("Subscriber: observed historical batch then live batch correctly.\n");
    zzdds_DomainParticipantFactory_release(factory);
    return 0;
}
