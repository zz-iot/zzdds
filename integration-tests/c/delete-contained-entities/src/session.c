/*
 * integration-tests/c/delete-contained-entities -- session.
 *
 * The entity under test. Builds a small tree (2 DataWriters, a plain
 * DataReader, a ContentFilteredTopic-backed DataReader, a ReadCondition
 * attached to a WaitSet) under one participant, exchanges a few samples
 * with the peer, then tears the whole tree down in one shot via
 * DomainParticipant_delete_contained_entities() instead of deleting each
 * child first -- the point of this scenario is exercising the cascade, not
 * manual teardown. See docs/design/integration-test-tier.md for the full
 * scenario spec.
 *
 * Core assertions: delete_contained_entities() returns RETCODE_OK, the
 * immediately-following delete_participant() ALSO returns RETCODE_OK (per
 * spec this only succeeds if the cascade genuinely left nothing dangling --
 * a real leaked child fails this with PRECONDITION_NOT_MET), and no
 * matched-status listener ever fires once teardown begins (a callback
 * firing after logical teardown began is a UAF-class bug this project has
 * hit before in teardown paths). The failure line says whether the callback
 * came during or after delete_contained_entities(), and names the endpoint
 * and its status.
 *
 * Required stdout markers: "Create topic:" x3, "Create writer for topic:"
 * x2, "Create reader for topic:" x2, "Session: torn down via
 * delete_contained_entities." Any failure path prints a line starting
 * "FAIL:" and exits nonzero.
 */
#include "session_event_zzdds.h"
#include "zzdds_c.h"
#include "zzdds.h"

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

#define SAMPLE_COUNT 5
#define RECEIVE_TARGET 2
#define READER_READY_TIMEOUT_MS 10000
#define RECEIVE_TIMEOUT_MS 20000
#define WAIT_STEP_SEC 1
#define POLL_PERIOD_MS 20

enum { PHASE_RUNNING, PHASE_DELETING, PHASE_DELETED };
static atomic_int phase = PHASE_RUNNING;

static void fail_if_torn_down(const char *callback, const char *topic, int32_t total_count,
                              int32_t total_count_change, int32_t current_count, int32_t current_count_change) {
    int p = atomic_load(&phase);
    if (p == PHASE_RUNNING) return;
    fprintf(stderr,
            "FAIL: listener fired %s delete_contained_entities: %s on %s "
            "(total_count=%d total_count_change=%d current_count=%d current_count_change=%d)\n",
            p == PHASE_DELETING ? "during" : "after", callback, topic, total_count, total_count_change,
            current_count, current_count_change);
    exit(1);
}

typedef struct {
    const char *topic;
    atomic_bool reader_ready;
} WriterSyncState;

typedef struct {
    const char *topic;
    atomic_bool matched;
} ReaderTag;

static void on_publication_matched_ex(DDS_DataWriter writer, const DDS_PublicationMatchedStatus *status, void *listener_data) {
    (void)writer;
    const WriterSyncState *state = (const WriterSyncState *)listener_data;
    fail_if_torn_down("on_publication_matched", state->topic, status->total_count, status->total_count_change,
                      status->current_count, status->current_count_change);
}

static void on_reliable_reader_ready(DDS_InstanceHandle_t reader_handle, bool is_ready, void *listener_data) {
    (void)reader_handle;
    WriterSyncState *state = (WriterSyncState *)listener_data;
    if (is_ready) atomic_store(&state->reader_ready, true);
}

/* Creates a writer with its extended listener installed from the start: a
 * reader discovered earlier matches inside creation, so a listener attached
 * afterwards could miss on_publication_matched and on_reliable_reader_ready. */
static DDS_DataWriter create_writer_ex(DDS_Publisher pub, DDS_Topic topic, const DDS_DataWriterQos *qos,
                                       WriterSyncState *state) {
    zzdds_DataWriterListenerEx listener_ex;
    memset(&listener_ex, 0, sizeof(listener_ex));
    listener_ex.listener_data = state;
    listener_ex.on_publication_matched = on_publication_matched_ex;
    listener_ex.on_reliable_reader_ready = on_reliable_reader_ready;
    return zzdds_Publisher_create_datawriter_ex(DDS_Publisher_as_zzdds_Publisher(pub), topic, qos, &listener_ex,
                                                DDS_PUBLICATION_MATCHED_STATUS);
}

static void on_subscription_matched(DDS_DataReader reader, const DDS_SubscriptionMatchedStatus *status, void *listener_data) {
    (void)reader;
    ReaderTag *tag = (ReaderTag *)listener_data;
    fail_if_torn_down("on_subscription_matched", tag->topic, status->total_count, status->total_count_change,
                      status->current_count, status->current_count_change);
    if (status->current_count > 0) atomic_store(&tag->matched, true);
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

    if (SessionEventTypeSupport_register(dp, "SessionEvent") != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: register SessionEventTypeSupport failed\n");
        return 1;
    }

    DDS_Topic out1_topic = DDS_DomainParticipant_create_topic(dp, "SessionOut1", "SessionEvent", NULL, NULL, 0);
    if (!out1_topic) {
        fprintf(stderr, "FAIL: create_topic(SessionOut1) failed\n");
        return 1;
    }
    printf("Create topic: SessionOut1\n");

    DDS_Topic out2_topic = DDS_DomainParticipant_create_topic(dp, "SessionOut2", "SessionEvent", NULL, NULL, 0);
    if (!out2_topic) {
        fprintf(stderr, "FAIL: create_topic(SessionOut2) failed\n");
        return 1;
    }
    printf("Create topic: SessionOut2\n");

    DDS_Topic in_topic = DDS_DomainParticipant_create_topic(dp, "SessionIn", "SessionEvent", NULL, NULL, 0);
    if (!in_topic) {
        fprintf(stderr, "FAIL: create_topic(SessionIn) failed\n");
        return 1;
    }
    printf("Create topic: SessionIn\n");

    DDS_Publisher pub = DDS_DomainParticipant_create_publisher(dp, NULL, NULL, 0);
    if (!pub) {
        fprintf(stderr, "FAIL: create_publisher() failed\n");
        return 1;
    }

    DDS_DataWriterQos dw_qos;
    DDS_Publisher_get_default_datawriter_qos(pub, &dw_qos);
    dw_qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;

    WriterSyncState out1_state, out2_state;
    memset(&out1_state, 0, sizeof(out1_state));
    memset(&out2_state, 0, sizeof(out2_state));
    out1_state.topic = "SessionOut1";
    out2_state.topic = "SessionOut2";
    DDS_DataWriter out1_dw = create_writer_ex(pub, out1_topic, &dw_qos, &out1_state);
    DDS_DataWriter out2_dw = create_writer_ex(pub, out2_topic, &dw_qos, &out2_state);
    if (!out1_dw || !out2_dw) {
        fprintf(stderr, "FAIL: create_datawriter_ex() failed\n");
        return 1;
    }
    printf("Create writer for topic: SessionOut1\n");
    printf("Create writer for topic: SessionOut2\n");

    DDS_Subscriber sub = DDS_DomainParticipant_create_subscriber(dp, NULL, NULL, 0);
    if (!sub) {
        fprintf(stderr, "FAIL: create_subscriber() failed\n");
        return 1;
    }

    DDS_DataReaderQos dr_qos;
    DDS_Subscriber_get_default_datareader_qos(sub, &dr_qos);
    dr_qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;

    /* Reader listeners are attached at creation, so their "never after
     * teardown" check covers the readers' whole lifetime. */
    static ReaderTag in_tag = {.topic = "SessionIn"};
    static ReaderTag cft_tag = {.topic = "SessionIn_cft"};
    DDS_DataReaderListener dr_listener;
    memset(&dr_listener, 0, sizeof(dr_listener));
    dr_listener.listener_data = &in_tag;
    dr_listener.on_subscription_matched = on_subscription_matched;

    DDS_TopicDescription in_desc = zzdds_topic_as_description(in_topic);
    DDS_DataReader in_dr = DDS_Subscriber_create_datareader(sub, in_desc, &dr_qos, &dr_listener, DDS_SUBSCRIPTION_MATCHED_STATUS);
    if (!in_dr) {
        fprintf(stderr, "FAIL: create_datareader(SessionIn) failed\n");
        return 1;
    }
    printf("Create reader for topic: SessionIn\n");

    /* Exercise CFT-collateral cleanup under the cascade -- this project has
     * a real CFT bug history (see docs/decisions.md). Trivial filter: just
     * needs to exist and be attached, not to actually narrow anything. */
    DDS_ContentFilteredTopic cft = DDS_DomainParticipant_create_contentfilteredtopic(dp, "SessionIn_cft", in_topic, "seq >= 0", NULL);
    if (!cft) {
        fprintf(stderr, "FAIL: create_contentfilteredtopic() failed\n");
        return 1;
    }
    DDS_TopicDescription cft_desc = DDS_ContentFilteredTopic_as_DDS_TopicDescription(cft);
    DDS_DataReaderListener cft_listener = dr_listener;
    cft_listener.listener_data = &cft_tag;
    DDS_DataReader cft_dr = DDS_Subscriber_create_datareader(sub, cft_desc, &dr_qos, &cft_listener, DDS_SUBSCRIPTION_MATCHED_STATUS);
    if (!cft_dr) {
        fprintf(stderr, "FAIL: create_datareader(SessionIn_cft) failed\n");
        return 1;
    }
    printf("Create reader for topic: SessionIn_cft\n");

    DDS_WaitSet ws = DDS_WaitSet_create();
    if (!ws) {
        fprintf(stderr, "FAIL: create_waitset() failed\n");
        return 1;
    }
    DDS_ReadCondition in_rc = DDS_DataReader_create_readcondition(in_dr, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE);
    if (!in_rc) {
        fprintf(stderr, "FAIL: create_readcondition() failed\n");
        return 1;
    }
    DDS_Condition in_cond = DDS_ReadCondition_as_DDS_Condition(in_rc);
    if (DDS_WaitSet_attach_condition(ws, in_cond) != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: attach_condition() failed\n");
        return 1;
    }

    SessionEventDataWriter out1_writer, out2_writer;
    SessionEventDataWriter_init(&out1_writer, out1_dw);
    SessionEventDataWriter_init(&out2_writer, out2_dw);
    SessionEventDataReader in_reader;
    SessionEventDataReader_init(&in_reader, in_dr);

    /* Gate writes on the peer's reader actually being registered, not just
     * matched -- matched-count alone (SEDP discovery) does not imply the
     * remote RELIABLE reader proxy has registered this writer yet; writing
     * before that is a real race this project has hit before (see
     * DataReaderListenerEx.on_reliable_writer_ready / on_reliable_reader_ready
     * in docs/roadmap.md). Every other example in this repo gates on this
     * signal before its first write -- do the same here. */
    for (int waited_ms = 0; !(atomic_load(&out1_state.reader_ready) && atomic_load(&out2_state.reader_ready)); waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= READER_READY_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: no reliable reader became ready within %ds\n", READER_READY_TIMEOUT_MS / 1000);
            return 1;
        }
        usleep(POLL_PERIOD_MS * 1000);
    }

    /* Both readers must match the peer's writer before teardown too: samples
     * on the plain reader do not mean the CFT reader has matched, and a first
     * match arriving late would fire its listener during the teardown. */
    for (int waited_ms = 0; !(atomic_load(&in_tag.matched) && atomic_load(&cft_tag.matched)); waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= READER_READY_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: readers not matched with the peer's writer within %ds (SessionIn=%s SessionIn_cft=%s)\n",
                    READER_READY_TIMEOUT_MS / 1000, atomic_load(&in_tag.matched) ? "true" : "false",
                    atomic_load(&cft_tag.matched) ? "true" : "false");
            return 1;
        }
        usleep(POLL_PERIOD_MS * 1000);
    }

    for (int seq = 0; seq < SAMPLE_COUNT; seq++) {
        SessionEvent ev;
        memset(&ev, 0, sizeof(ev));
        ev.seq = seq;
        if (SessionEventDataWriter_write(&out1_writer, &ev, DDS_HANDLE_NIL) != 0 ||
            SessionEventDataWriter_write(&out2_writer, &ev, DDS_HANDLE_NIL) != 0)
        {
            fprintf(stderr, "FAIL: write() failed at seq=%d\n", seq);
            return 1;
        }
    }
    printf("Session: wrote %d samples on SessionOut1/SessionOut2\n", SAMPLE_COUNT);

    int received = 0;
    DDS_Duration_t wait_step = {WAIT_STEP_SEC, 0};
    int waited_ms = 0;
    SessionEvent values[SAMPLE_COUNT];
    DDS_SampleInfo infos[SAMPLE_COUNT];
    while (received < RECEIVE_TARGET) {
        if (waited_ms >= RECEIVE_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: session did not receive from peer within %ds (got %d)\n", RECEIVE_TIMEOUT_MS / 1000, received);
            return 1;
        }
        DDS_ConditionSeq active;
        memset(&active, 0, sizeof(active));
        DDS_ReturnCode_t wr = DDS_WaitSet_wait(ws, &active, &wait_step);
        if (wr == DDS_RETCODE_TIMEOUT) {
            waited_ms += WAIT_STEP_SEC * 1000;
            continue;
        }
        if (wr != DDS_RETCODE_OK) {
            fprintf(stderr, "FAIL: WaitSet.wait() returned %d\n", wr);
            return 1;
        }
        DDS_ConditionSeq_free(&active);

        int n = SessionEventDataReader_take_n(&in_reader, values, infos, SAMPLE_COUNT,
                                               DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE);
        for (int i = 0; i < n; i++) {
            if (infos[i].valid_data) received++;
        }
    }
    printf("Session: received %d samples from peer.\n", received);

    /* Deleting a reliable writer drops what its readers have not
     * acknowledged: wait for the peer's acks before the teardown. */
    DDS_Duration_t ack_timeout = {.sec = 10, .nanosec = 0};
    DDS_DataWriter ack_writers[2] = {out1_dw, out2_dw};
    for (int i = 0; i < 2; i++) {
        DDS_ReturnCode_t ack_rc = DDS_DataWriter_wait_for_acknowledgments(ack_writers[i], &ack_timeout);
        if (ack_rc != DDS_RETCODE_OK) {
            fprintf(stderr, "FAIL: wait_for_acknowledgments() returned %d\n", ack_rc);
            return 1;
        }
    }

    /* The core test: tear the whole tree down in one shot instead of
     * deleting out1_dw/out2_dw/in_dr/cft_dr/cft one at a time. */
    atomic_store(&phase, PHASE_DELETING);

    DDS_ReturnCode_t rc1 = DDS_DomainParticipant_delete_contained_entities(dp);
    if (rc1 != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: delete_contained_entities() returned %d, expected RETCODE_OK\n", rc1);
        return 1;
    }
    atomic_store(&phase, PHASE_DELETED);

    DDS_ReturnCode_t rc2 = DDS_DomainParticipantFactory_delete_participant(dds_factory, dp);
    if (rc2 != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: delete_participant() returned %d after delete_contained_entities -- "
                        "cascade left something dangling\n", rc2);
        return 1;
    }

    DDS_WaitSet_destroy(ws);
    printf("Session: torn down via delete_contained_entities.\n");

    zzdds_DomainParticipantFactory_release(factory);
    return 0;
}
