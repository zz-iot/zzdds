/*
 * c/hello_world -- subscriber. Direct C port of zig/hello_world/subscriber.zig;
 * see docs/design/hello-world-reference-app.md at the repo root for the
 * full spec. Demonstrates DataReaderListener::on_data_available: every
 * sample is checked against the next expected `count` (fail fast -- any
 * gap or reorder is a hard error), and once all 10 arrive in order this
 * process tears its reader down immediately, which is what lets the
 * publisher's matched reader count drop back to zero and exit.
 *
 * Required stdout markers (see the spec doc): "Create topic:", "Create
 * reader for topic:", "Subscriber: received count=", "Subscriber: received
 * all 10 samples in order." Any failure path prints a line starting
 * "FAIL:" and exits nonzero.
 */
#include "hello_world_zzdds.h"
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

#define EXPECTED_SAMPLES 10
#define RECEIVE_TIMEOUT_MS 30000
#define POLL_PERIOD_MS 20

typedef struct {
    HelloWorldDataReader *reader;
    /* Only ever touched from the listener's dispatch thread -- see
     * on_data_available. */
    int32_t expected_next;
    portable_atomic_t all_received;
} SubState;

static void on_data_available(DDS_DataReader the_reader, void *listener_data) {
    (void)the_reader;
    SubState *state = (SubState *)listener_data;

    for (;;) {
        HelloWorld value;
        DDS_SampleInfo info;
        memset(&value, 0, sizeof(value));
        memset(&info, 0, sizeof(info));
        uint8_t buf[512];
        size_t cdr_len = 0;

        int rc = HelloWorldDataReader_take(state->reader, &value, &info, buf, sizeof(buf), &cdr_len);
        if (rc == DDS_RETCODE_NO_DATA) break;
        if (rc != DDS_RETCODE_OK) {
            fprintf(stderr, "FAIL: take() CDR error (rc=%d)\n", rc);
            exit(1);
        }
        /* Defensive, not load-bearing: rc == DDS_RETCODE_OK already means a
         * real sample was taken and deserialized. Kept in case a dispose/
         * unregister-only sample (key data, no real payload) ever reaches
         * this reader -- still nothing to print, but not an error either. */
        if (!info.valid_data) break;

        if (value.count != state->expected_next) {
            fprintf(stderr, "FAIL: expected count=%d but got count=%d\n", state->expected_next, value.count);
            exit(1);
        }

        printf("Subscriber: received count=%d message=\"%s\"\n", value.count, value.message);
        state->expected_next++;

        if (state->expected_next == EXPECTED_SAMPLES) {
            patomic_store(&state->all_received, true);
        }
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

    if (HelloWorldTypeSupport_register(dp, "HelloWorld") != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: register_type_support failed\n");
        return 1;
    }

    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "HelloWorld", "HelloWorld", NULL, NULL, 0);
    if (!topic) {
        fprintf(stderr, "FAIL: create_topic() failed\n");
        return 1;
    }
    printf("Create topic: HelloWorld\n");

    DDS_Subscriber sub = DDS_DomainParticipant_create_subscriber(dp, NULL, NULL, 0);
    if (!sub) {
        fprintf(stderr, "FAIL: create_subscriber() failed\n");
        return 1;
    }

    DDS_DataReaderQos dr_qos;
    DDS_Subscriber_get_default_datareader_qos(sub, &dr_qos);
    dr_qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;

    SubState state;
    state.reader = NULL;
    state.expected_next = 0;
    state.all_received = false;

    DDS_DataReaderListener listener;
    memset(&listener, 0, sizeof(listener));
    listener.listener_data = &state;
    listener.on_data_available = on_data_available;

    DDS_TopicDescription topic_desc = zzdds_topic_as_description(topic);
    DDS_DataReader dr = DDS_Subscriber_create_datareader(sub, topic_desc, &dr_qos, &listener, DDS_DATA_AVAILABLE_STATUS);
    if (!dr) {
        fprintf(stderr, "FAIL: create_datareader() failed\n");
        return 1;
    }
    printf("Create reader for topic: HelloWorld\n");

    HelloWorldDataReader reader;
    HelloWorldDataReader_init(&reader, dr);
    state.reader = &reader;

    printf("Subscriber: waiting for %d samples...\n", EXPECTED_SAMPLES);
    for (int waited_ms = 0; !patomic_load(&state.all_received); waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= RECEIVE_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: only received %d/%d samples within %ds\n",
                    state.expected_next, EXPECTED_SAMPLES, RECEIVE_TIMEOUT_MS / 1000);
            return 1;
        }
        sleep_ms(POLL_PERIOD_MS);
    }

    /* Tear the reader down immediately -- the publisher is blocked waiting
     * for our matched-reader count to drop back to zero. */
    DDS_Subscriber_delete_datareader(sub, dr);

    printf("Subscriber: received all %d samples in order.\n", EXPECTED_SAMPLES);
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
