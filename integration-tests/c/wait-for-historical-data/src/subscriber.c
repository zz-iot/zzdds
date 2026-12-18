/*
 * integration-tests/c/wait-for-historical-data -- subscriber (the late
 * joiner). See docs/design/integration-test-tier.md for the full scenario
 * spec. This is the entity under test, and goes further than
 * examples/c/catchup/src/subscriber.c's demonstration in two ways:
 *
 * The harness starts this process only once the publisher has written its
 * whole historical batch (see interop/wait_for_historical_data_cross_binding_test.py),
 * so the reader below always joins late and the batch can only reach it by
 * TRANSIENT_LOCAL replay.
 *
 * 1. Unmatched case first: a TRANSIENT_LOCAL reader on UNPUBLISHED_TOPIC,
 *    which no process ever writes, calls wait_for_historical_data() with a
 *    short, non-zero max_wait and requires RETCODE_OK. With no writer matched,
 *    nothing owes the reader history, so the call returns OK at once
 *    (docs/design/concurrency/operations.md#historical-wait-compatibility). An
 *    earlier version waited for a first writer to match instead, and returned
 *    TIMEOUT here.
 * 2. Then the reader under test, on HistoryEvent, waits for the publisher's
 *    writer to match, then makes a generous-timeout wait_for_historical_data()
 *    call and confirms the full historical batch actually landed by the time it
 *    returns -- unblocking only once durable replay has actually happened,
 *    rather than on its own timer. It confirms that by taking from the
 *    reader itself, before any listener is attached: the call promises the
 *    samples are in the reader, not that a listener has run (on the shared
 *    runtime, on_data_available runs later, as a runtime turn).
 *
 * Required stdout markers: "Create topic:", "Subscriber: unmatched check (no
 * writer on its topic) returned OK at once.", "Create reader for topic:",
 * "Subscriber: wait_for_historical_data() returned", "HISTORICAL BATCH
 * COMPLETE (8 samples)", "LIVE SAMPLE seq_num=", "Subscriber: observed
 * historical batch then live batch correctly." Any failure path prints a line
 * starting "FAIL:" and exits nonzero.
 */
#include "history_event_zzdds.h"
#include "zzdds_c.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
/* No <unistd.h> on Windows: the usleep()/sleep() this file uses, on Sleep(). */
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
static inline void usleep(unsigned long us) { Sleep((DWORD)(us / 1000)); }
static inline void sleep(unsigned s) { Sleep((DWORD)s * 1000); }
#else
#include <unistd.h>
#endif

#define HISTORICAL_COUNT 8
#define LIVE_COUNT 4
#define UNMATCHED_WAIT_NSEC (300 * 1000 * 1000)
#define HISTORICAL_WAIT_TIMEOUT_S 15
#define RECEIVE_TIMEOUT_MS 30000
#define POLL_PERIOD_MS 20
/* A topic of the same type that no process ever writes, for the unmatched case. */
#define UNPUBLISHED_TOPIC "HistoryEventUnpublished"

typedef struct {
    HistoryEventDataReader *reader;
    atomic_bool historical_received[8];
    atomic_bool live_received[4];
    atomic_bool historical_confirmed;
    atomic_bool all_done;
} SubState;

/* Pure readiness check -- does NOT store all_done itself. Callers decide
 * when it's safe to actually commit the flag (see on_data_available's
 * deferred-store comment: main() deletes the reader as soon as it observes
 * all_done, so storing it while still inside a take loop would let
 * delete_datareader() race that same invocation's next take() call). */
static bool ready_to_finish(SubState *state) {
    if (!atomic_load(&state->historical_confirmed)) return false;
    for (int i = 0; i < LIVE_COUNT; i++) {
        if (!atomic_load(&state->live_received[i])) return false;
    }
    return true;
}

/* Takes everything the reader holds, recording each seq_num. */
static void take_available(SubState *state) {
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
            atomic_store(&state->historical_received[seq_num], true);
        } else if (seq_num >= HISTORICAL_COUNT && seq_num < HISTORICAL_COUNT + LIVE_COUNT) {
            printf("LIVE SAMPLE seq_num=%d\n", seq_num);
            atomic_store(&state->live_received[seq_num - HISTORICAL_COUNT], true);
            if (!atomic_load(&state->all_done) && !became_done && ready_to_finish(state)) {
                became_done = true;
            }
        } else {
            fprintf(stderr, "FAIL: unexpected seq_num=%d\n", seq_num);
            exit(1);
        }
    }

    if (became_done) {
        atomic_store(&state->all_done, true);
    }
}

static void on_data_available(DDS_DataReader the_reader, void *listener_data) {
    (void)the_reader;
    take_available((SubState *)listener_data);
}

static uint32_t parse_domain(int argc, char **argv) {
    for (int i = 1; i < argc - 1; i++) {
        if (strcmp(argv[i], "-d") == 0 || strcmp(argv[i], "--domain") == 0) {
            return (uint32_t)strtoul(argv[i + 1], NULL, 10);
        }
    }
    return 0;
}

/* A reader's current matched count, for saying which endpoint a timeout is about. */
static int reader_matched(DDS_DataReader dr) {
    DDS_SubscriptionMatchedStatus status = {0};
    return DDS_DataReader_get_subscription_matched_status(dr, &status) == DDS_RETCODE_OK ? status.current_count : -1;
}

/* Polls until a writer matches `dr`, for up to HISTORICAL_WAIT_TIMEOUT_S.
 * Returns 1 once one has, 0 if none did. */
static int wait_for_match(DDS_DataReader dr) {
    for (int waited_ms = 0; waited_ms < HISTORICAL_WAIT_TIMEOUT_S * 1000; waited_ms += POLL_PERIOD_MS) {
        if (reader_matched(dr) > 0) return 1;
        usleep(POLL_PERIOD_MS * 1000);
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
    for (int i = 0; i < HISTORICAL_COUNT; i++) atomic_init(&state.historical_received[i], false);
    for (int i = 0; i < LIVE_COUNT; i++) atomic_init(&state.live_received[i], false);
    atomic_init(&state.historical_confirmed, false);
    atomic_init(&state.all_done, false);

    DDS_DataReaderListener listener;
    memset(&listener, 0, sizeof(listener));
    listener.listener_data = &state;
    listener.on_data_available = on_data_available;

    /* Unmatched case -- see this file's header comment. No process writes
     * UNPUBLISHED_TOPIC, so nothing owes this reader history: a non-zero
     * max_wait returns OK at once. */
    DDS_Topic unpublished = DDS_DomainParticipant_create_topic(dp, UNPUBLISHED_TOPIC, "HistoryEvent", NULL, NULL, 0);
    if (!unpublished) {
        fprintf(stderr, "FAIL: create_topic(" UNPUBLISHED_TOPIC ") failed\n");
        return 1;
    }
    DDS_DataReader unmatched_dr = DDS_Subscriber_create_datareader(sub, zzdds_topic_as_description(unpublished), &dr_qos, NULL, 0);
    if (!unmatched_dr) {
        fprintf(stderr, "FAIL: create_datareader(" UNPUBLISHED_TOPIC ") failed\n");
        return 1;
    }
    DDS_Duration_t unmatched_wait;
    unmatched_wait.sec = 0;
    unmatched_wait.nanosec = UNMATCHED_WAIT_NSEC;
    DDS_ReturnCode_t unmatched_rc = DDS_DataReader_wait_for_historical_data(unmatched_dr, &unmatched_wait);
    if (unmatched_rc != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: wait_for_historical_data() with no writer matched returned %d, expected RETCODE_OK\n", unmatched_rc);
        return 1;
    }
    DDS_Subscriber_delete_datareader(sub, unmatched_dr);
    printf("Subscriber: unmatched check (no writer on its topic) returned OK at once.\n");

    /* Create with no listener attached yet: it is attached only once the
     * historical batch has been taken and checked below, so until then
     * nothing else takes from the reader. */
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

    /* The positive case: wait for the publisher's writer to match, then
     * block until its TRANSIENT_LOCAL historical replay has actually landed,
     * before taking anything. wait_for_historical_data() waits for the
     * writers matched when it is called, so the match comes first. */
    if (!wait_for_match(dr)) {
        fprintf(stderr, "FAIL: no writer matched within %d s\n", HISTORICAL_WAIT_TIMEOUT_S);
        return 1;
    }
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
     * historical sample must already be in the reader. */
    take_available(&state);
    int historical_count = 0;
    for (int i = 0; i < HISTORICAL_COUNT; i++) {
        if (atomic_load(&state.historical_received[i])) historical_count++;
    }
    if (historical_count != HISTORICAL_COUNT) {
        fprintf(stderr, "FAIL: wait_for_historical_data() returned OK but only %d/%d historical samples were actually received\n", historical_count, HISTORICAL_COUNT);
        return 1;
    }
    printf("HISTORICAL BATCH COMPLETE (%d samples)\n", HISTORICAL_COUNT);
    atomic_store(&state.historical_confirmed, true);
    if (ready_to_finish(&state)) {
        atomic_store(&state.all_done, true);
    } else if (DDS_DataReader_set_listener(dr, &listener, DDS_DATA_AVAILABLE_STATUS) != DDS_RETCODE_OK) {
        /* The rest of the live batch; set_listener() fires at once for
         * anything that arrived meanwhile. */
        fprintf(stderr, "FAIL: set_listener() failed\n");
        return 1;
    }

    for (int waited_ms = 0; !atomic_load(&state.all_done); waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= RECEIVE_TIMEOUT_MS) {
            fprintf(stderr, "  matched: reader=%d\n", reader_matched(dr));
            fprintf(stderr, "FAIL: did not observe the full live batch within %ds\n", RECEIVE_TIMEOUT_MS / 1000);
            return 1;
        }
        usleep(POLL_PERIOD_MS * 1000);
    }

    DDS_Subscriber_delete_datareader(sub, dr);

    printf("Subscriber: observed historical batch then live batch correctly.\n");
    zzdds_DomainParticipantFactory_release(factory);
    return 0;
}
