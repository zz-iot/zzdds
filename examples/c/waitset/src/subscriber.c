/*
 * c/waitset -- subscriber. Direct C port of zig/waitset/subscriber.zig; see
 * docs/design/waitset-reference-app.md at the repo root for the full spec.
 *
 * One WaitSet, four conditions attached simultaneously:
 *
 *   - StatusCondition (SUBSCRIPTION_MATCHED_STATUS) -- logs the match.
 *   - QueryCondition ("priority > %0", param "4") -- real attach/trigger/
 *     query-expression/parameters exercise. Drained via the generated
 *     WaitsetSampleDataReader_take_w_condition (what the OMG spec calls
 *     take_w_condition, and part of the typed DataReader's implicit IDL on
 *     every binding -- see zidl/CHANGELOG.md (v0.3.0-v0.3.4) for the writeup on closing
 *     this gap).
 *   - ReadCondition (any sample/view/instance state) -- same trigger
 *     condition as QueryCondition above.
 *   - GuardCondition -- same watchdog-thread pattern as the publisher.
 *
 * Like publisher.c, branches on membership in wait()'s returned
 * DDS_ConditionSeq -- see that file's comment for the full reasoning.
 *
 * Required stdout markers: "Create topic:", "Create reader for topic:",
 * "Subscriber: writer matched", "Subscriber: high-priority count=",
 * "Subscriber: low-priority count=", "Subscriber: received all 10
 * samples.", "Subscriber: done." Any failure path prints a line starting
 * "FAIL:" and exits nonzero.
 */
#include "waitset_sample_zzdds.h"
#include "zzdds_c.h"
#include "zzdds.h"

#include <stdlib.h> /* malloc/free, used below before this file's own <stdlib.h> include */
#ifdef _WIN32
#include <windows.h>
typedef HANDLE portable_thread_t;
typedef struct { void *(*fn)(void *); void *arg; } portable_thread_start_t;
static DWORD WINAPI portable_thread_trampoline(LPVOID p) {
    portable_thread_start_t *s = (portable_thread_start_t *)p;
    void *(*fn)(void *) = s->fn;
    void *arg = s->arg;
    free(s);
    fn(arg);
    return 0;
}
static int portable_thread_create(portable_thread_t *t, void *(*fn)(void *), void *arg) {
    portable_thread_start_t *s = (portable_thread_start_t *)malloc(sizeof(*s));
    if (!s) return -1;
    s->fn = fn;
    s->arg = arg;
    *t = CreateThread(NULL, 0, portable_thread_trampoline, s, 0, NULL);
    if (!*t) { free(s); return -1; }
    return 0;
}
static void portable_thread_join(portable_thread_t t) { WaitForSingleObject(t, INFINITE); CloseHandle(t); }
#else
#include <pthread.h>
typedef pthread_t portable_thread_t;
static int portable_thread_create(portable_thread_t *t, void *(*fn)(void *), void *arg) { return pthread_create(t, NULL, fn, arg); }
static void portable_thread_join(portable_thread_t t) { pthread_join(t, NULL); }
#endif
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

#define EXPECTED_SAMPLES 10
#define HIGH_PRIORITY_THRESHOLD "4" /* priority > 4 => count 5..9 */
#define WAIT_STEP_SEC 1
#define OVERALL_DEADLINE_MS 30000
#define WATCHDOG_POLL_MS 50

typedef struct {
    DDS_GuardCondition gc;
    portable_atomic_t stop;
} Watchdog;

static void *watchdog_run(void *arg) {
    Watchdog *w = (Watchdog *)arg;
    int elapsed_ms = 0;
    while (!patomic_load(&w->stop)) {
        if (elapsed_ms >= OVERALL_DEADLINE_MS) {
            printf("Watchdog: overall deadline exceeded, triggering GuardCondition\n");
            DDS_GuardCondition_set_trigger_value(w->gc, true);
            return NULL;
        }
        sleep_ms(WATCHDOG_POLL_MS);
        elapsed_ms += WATCHDOG_POLL_MS;
    }
    return NULL;
}

static bool condition_active(const DDS_ConditionSeq *active, DDS_Condition c) {
    for (uint32_t i = 0; i < active->_length; i++) {
        if (active->_buffer[i] == c) return true;
    }
    return false;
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

    /* The process-wide factory, as every binding gets it. It is borrowed:
     * DDS_DomainParticipantFactory_delete_instance() frees it, and refuses
     * while any participant remains. */
    DDS_DomainParticipantFactory dds_factory = DDS_DomainParticipantFactory_get_instance();
    if (dds_factory == NULL) {
        fprintf(stderr, "FAIL: DDS_DomainParticipantFactory_get_instance() failed\n");
        return 1;
    }

    DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(dds_factory, domain_id, NULL, NULL, 0);
    if (!dp) {
        fprintf(stderr, "FAIL: create_participant() failed on domain %u\n", domain_id);
        return 1;
    }

    /* Unlike hello_world, this registration's get_field callback actually
     * matters here -- the QueryCondition's "priority > %0" expression needs
     * field-level access to evaluate. */
    if (WaitsetSampleTypeSupport_register(dp, "WaitsetSample") != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: register_type_support failed\n");
        return 1;
    }

    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "WaitsetSample", "WaitsetSample", NULL, NULL, 0);
    if (!topic) {
        fprintf(stderr, "FAIL: create_topic() failed\n");
        return 1;
    }
    printf("Create topic: WaitsetSample\n");

    DDS_Subscriber sub = DDS_DomainParticipant_create_subscriber(dp, NULL, NULL, 0);
    if (!sub) {
        fprintf(stderr, "FAIL: create_subscriber() failed\n");
        return 1;
    }

    DDS_DataReaderQos dr_qos;
    DDS_Subscriber_get_default_datareader_qos(sub, &dr_qos);
    dr_qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;

    DDS_TopicDescription topic_desc = zzdds_topic_as_description(topic);
    DDS_DataReader dr = DDS_Subscriber_create_datareader(sub, topic_desc, &dr_qos, NULL, 0);
    if (!dr) {
        fprintf(stderr, "FAIL: create_datareader() failed\n");
        return 1;
    }
    printf("Create reader for topic: WaitsetSample\n");

    /* ── WaitSet setup: all four condition types on one WaitSet ── */

    DDS_WaitSet ws = DDS_WaitSet_create();
    if (!ws) {
        fprintf(stderr, "FAIL: create_waitset() failed\n");
        return 1;
    }

    DDS_Entity dr_entity = DDS_DataReader_as_DDS_Entity(dr);
    DDS_StatusCondition sc = DDS_Entity_get_statuscondition(dr_entity);
    if (DDS_StatusCondition_set_enabled_statuses(sc, DDS_SUBSCRIPTION_MATCHED_STATUS) != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: set_enabled_statuses() failed\n");
        return 1;
    }

    DDS_ReadCondition rc_cond = DDS_DataReader_create_readcondition(dr, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE);
    if (!rc_cond) {
        fprintf(stderr, "FAIL: create_readcondition() failed\n");
        return 1;
    }

    char *param_bufs[1] = {HIGH_PRIORITY_THRESHOLD};
    DDS_StringSeq params;
    params._maximum = 1;
    params._length = 1;
    params._buffer = param_bufs;
    params._release = false;
    DDS_QueryCondition qc_cond = DDS_DataReader_create_querycondition(
        dr, DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE,
        "priority > %0", &params);
    if (!qc_cond) {
        fprintf(stderr, "FAIL: create_querycondition() failed\n");
        return 1;
    }

    DDS_GuardCondition gc = DDS_GuardCondition_create();
    if (!gc) {
        fprintf(stderr, "FAIL: create_guardcondition() failed\n");
        return 1;
    }

    /* Computed once and reused for both attach and the wait loop's
     * membership checks below -- each is `==`-comparable against whatever
     * wait() later returns for the same underlying condition, including
     * qc_cond's two-level QueryCondition -> ReadCondition -> Condition
     * upcast. */
    DDS_Condition sc_cond = DDS_StatusCondition_as_DDS_Condition(sc);
    DDS_Condition rc_as_cond = DDS_ReadCondition_as_DDS_Condition(rc_cond);
    DDS_Condition qc_as_cond = DDS_ReadCondition_as_DDS_Condition(DDS_QueryCondition_as_DDS_ReadCondition(qc_cond));
    DDS_Condition gc_cond = DDS_GuardCondition_as_DDS_Condition(gc);

    if (DDS_WaitSet_attach_condition(ws, sc_cond) != DDS_RETCODE_OK ||
        DDS_WaitSet_attach_condition(ws, rc_as_cond) != DDS_RETCODE_OK ||
        DDS_WaitSet_attach_condition(ws, qc_as_cond) != DDS_RETCODE_OK ||
        DDS_WaitSet_attach_condition(ws, gc_cond) != DDS_RETCODE_OK)
    {
        fprintf(stderr, "FAIL: attach_condition() failed\n");
        return 1;
    }

    /* WaitSet.get_conditions() -- all four attached conditions, regardless
     * of trigger state, distinct from wait()'s own out-param (only the ones
     * that triggered *this* call). Otherwise unexercised anywhere in this
     * project; a real assertion here (not just a call) is nearly free given
     * this WaitSet's attached set is already known exactly. */
    {
        DDS_ConditionSeq attached;
        memset(&attached, 0, sizeof(attached));
        if (DDS_WaitSet_get_conditions(ws, &attached) != DDS_RETCODE_OK) {
            fprintf(stderr, "FAIL: WaitSet_get_conditions() failed\n");
            return 1;
        }
        if (attached._length != 4) {
            fprintf(stderr, "FAIL: WaitSet_get_conditions() returned %u conditions, expected 4\n", attached._length);
            DDS_ConditionSeq_free(&attached);
            return 1;
        }
        DDS_ConditionSeq_free(&attached);
    }

    Watchdog watchdog;
    watchdog.gc = gc;
    watchdog.stop = false;
    portable_thread_t watchdog_thread;
    if (portable_thread_create(&watchdog_thread, watchdog_run, &watchdog) != 0) {
        fprintf(stderr, "FAIL: watchdog thread creation failed\n");
        return 1;
    }

    /* ── Main loop: wait, branch on which conditions triggered ── */

    WaitsetSampleDataReader reader;
    WaitsetSampleDataReader_init(&reader, dr);
    DDS_Duration_t wait_step = {WAIT_STEP_SEC, 0};
    int received = 0;
    bool matched_logged = false;
    while (received < EXPECTED_SAMPLES) {
        DDS_ConditionSeq active;
        memset(&active, 0, sizeof(active));
        DDS_ReturnCode_t wr = DDS_WaitSet_wait(ws, &active, &wait_step);
        if (wr == DDS_RETCODE_TIMEOUT) continue;
        if (wr != DDS_RETCODE_OK) {
            fprintf(stderr, "FAIL: WaitSet.wait() returned %d\n", wr);
            return 1;
        }

        bool gc_triggered = condition_active(&active, gc_cond);
        bool sc_triggered = condition_active(&active, sc_cond);
        bool query_triggered = condition_active(&active, qc_as_cond);
        bool read_triggered = condition_active(&active, rc_as_cond);
        DDS_ConditionSeq_free(&active);

        if (gc_triggered) {
            fprintf(stderr, "FAIL: watchdog fired -- only received %d/%d samples\n", received, EXPECTED_SAMPLES);
            return 1;
        }
        if (!matched_logged && sc_triggered) {
            DDS_SubscriptionMatchedStatus status;
            DDS_DataReader_get_subscription_matched_status(dr, &status);
            if (status.current_count > 0) {
                printf("Subscriber: writer matched\n");
                matched_logged = true;
            }
        }

        if (!query_triggered && !read_triggered) continue;

        /* Drain the high-priority subset first via take_w_condition, then
         * whatever's left via a plain take_n. These are two separate calls,
         * each independently locking/unlocking the reader -- a sample can
         * arrive (from the RTPS receive thread) in the gap between them,
         * missing the first (query) take and getting swept up by the
         * second (unfiltered) one. Confirmed as a real, reproducible race
         * in zig/waitset and cpp/waitset (not just in theory): a
         * high-priority sample occasionally printed as "low-priority"
         * (still correctly *received*, just mislabeled) despite
         * take_w_condition's own filtering being correct at the instant it
         * ran. So: still call both -- take_w_condition is still genuinely
         * exercised, and still does the real draining -- but decide the
         * *label* from each sample's own already-deserialized `priority`
         * field rather than trusting which call it came from. */
        WaitsetSample high_values[EXPECTED_SAMPLES];
        DDS_SampleInfo high_infos[EXPECTED_SAMPLES];
        memset(high_values, 0, sizeof(high_values));
        memset(high_infos, 0, sizeof(high_infos));
        int n_high = WaitsetSampleDataReader_take_w_condition(
            &reader, DDS_QueryCondition_as_DDS_ReadCondition(qc_cond), high_values, high_infos, EXPECTED_SAMPLES);

        WaitsetSample low_values[EXPECTED_SAMPLES];
        DDS_SampleInfo low_infos[EXPECTED_SAMPLES];
        memset(low_values, 0, sizeof(low_values));
        memset(low_infos, 0, sizeof(low_infos));
        int n_low = WaitsetSampleDataReader_take_n(&reader, low_values, low_infos, EXPECTED_SAMPLES,
                                                     DDS_ANY_SAMPLE_STATE, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE);

        for (int i = 0; i < n_high; i++) {
            if (!high_infos[i].valid_data) continue;
            if (high_values[i].priority > 4) {
                printf("Subscriber: high-priority count=%d priority=%d\n", high_values[i].count, high_values[i].priority);
            } else {
                printf("Subscriber: low-priority count=%d priority=%d\n", high_values[i].count, high_values[i].priority);
            }
            received++;
        }
        for (int i = 0; i < n_low; i++) {
            if (!low_infos[i].valid_data) continue;
            if (low_values[i].priority > 4) {
                printf("Subscriber: high-priority count=%d priority=%d\n", low_values[i].count, low_values[i].priority);
            } else {
                printf("Subscriber: low-priority count=%d priority=%d\n", low_values[i].count, low_values[i].priority);
            }
            received++;
        }
    }

    printf("Subscriber: received all %d samples.\n", EXPECTED_SAMPLES);

    patomic_store(&watchdog.stop, true);
    portable_thread_join(watchdog_thread);

    /* Well-behaved cleanup: detach and delete every condition explicitly
     * before tearing the reader down (contrast with publisher.c, which
     * deliberately does *not* do this for its StatusCondition). */
    DDS_WaitSet_detach_condition(ws, DDS_StatusCondition_as_DDS_Condition(sc));
    DDS_WaitSet_detach_condition(ws, DDS_ReadCondition_as_DDS_Condition(rc_cond));
    DDS_WaitSet_detach_condition(ws, DDS_ReadCondition_as_DDS_Condition(DDS_QueryCondition_as_DDS_ReadCondition(qc_cond)));
    DDS_WaitSet_detach_condition(ws, DDS_GuardCondition_as_DDS_Condition(gc));
    DDS_DataReader_delete_readcondition(dr, rc_cond);
    DDS_DataReader_delete_readcondition(dr, DDS_QueryCondition_as_DDS_ReadCondition(qc_cond));
    DDS_Subscriber_delete_datareader(sub, dr);

    DDS_GuardCondition_destroy(gc);
    DDS_WaitSet_destroy(ws);

    printf("Subscriber: done.\n");
    /* delete_participant refuses while the participant still contains
     * entities, and delete_instance while any participant remains. */
    if (DDS_DomainParticipant_delete_contained_entities(dp) != DDS_RETCODE_OK
        || DDS_DomainParticipantFactory_delete_participant(dds_factory, dp) != DDS_RETCODE_OK
        || DDS_DomainParticipantFactory_delete_instance() != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: deleting the participant or the factory failed\n");
        return 1;
    }
    return 0;
}
