/*
 * c/hello_world -- publisher. Direct C port of zig/hello_world/publisher.zig;
 * see docs/design/hello-world-reference-app.md at the repo root for the
 * full spec. Demonstrates:
 *
 *   1. zzdds's DataWriterListenerEx::on_reliable_reader_ready extension --
 *      write only once a matched RELIABLE reader has actually completed the
 *      AckNack/Heartbeat handshake, not just SEDP discovery.
 *   2. Clean shutdown gated on PublicationMatchedStatus.current_count
 *      returning to zero -- waiting for the subscriber to tear its reader
 *      down, not just for our own writes to finish.
 *
 * Required stdout markers (see the spec doc): "Create topic:", "Create
 * writer for topic:", "on_reliable_reader_ready", "Publisher: wrote
 * count=", "on_publication_matched", "Publisher: done." Any failure path
 * prints a line starting "FAIL:" and exits nonzero.
 */
#include "hello_world_zzdds.h"
#include "zzdds_c.h"
#include "zzdds.h"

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

#define SAMPLE_COUNT 10
#define READER_READY_TIMEOUT_MS 10000
#define DRAIN_TIMEOUT_MS 15000
#define POLL_PERIOD_MS 20

typedef struct {
    portable_atomic_t reader_ready;
    portable_atomic_t ever_matched;
    portable_atomic_t matched_current_count;
} PubState;

static void on_reliable_reader_ready(DDS_InstanceHandle_t reader_handle, bool is_ready, void *listener_data) {
    (void)reader_handle;
    PubState *state = (PubState *)listener_data;
    if (is_ready) patomic_store(&state->reader_ready, true);
    printf("on_reliable_reader_ready() is_ready=%s\n", is_ready ? "true" : "false");
}

static void on_publication_matched(DDS_DataWriter writer, const DDS_PublicationMatchedStatus *status, void *listener_data) {
    (void)writer;
    PubState *state = (PubState *)listener_data;
    patomic_store(&state->matched_current_count, status->current_count);
    if (status->current_count > 0) patomic_store(&state->ever_matched, true);
    printf("on_publication_matched() current_count=%d\n", status->current_count);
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

    DDS_Publisher pub = DDS_DomainParticipant_create_publisher(dp, NULL, NULL, 0);
    if (!pub) {
        fprintf(stderr, "FAIL: create_publisher() failed\n");
        return 1;
    }

    DDS_DataWriterQos dw_qos;
    DDS_Publisher_get_default_datawriter_qos(pub, &dw_qos);
    dw_qos.reliability.kind = DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;

    PubState state;
    state.reader_ready = false;
    state.ever_matched = false;
    state.matched_current_count = 0;

    /* The extended listener is passed at creation, through zzdds's Publisher
     * extension view: a reader discovered earlier matches inside
     * create_datawriter, so a listener attached afterwards could miss
     * on_publication_matched and on_reliable_reader_ready. */
    zzdds_DataWriterListenerEx listener_ex;
    memset(&listener_ex, 0, sizeof(listener_ex));
    listener_ex.listener_data = &state;
    listener_ex.on_publication_matched = on_publication_matched;
    listener_ex.on_reliable_reader_ready = on_reliable_reader_ready;
    DDS_DataWriter dw = zzdds_Publisher_create_datawriter_ex(
        DDS_Publisher_as_zzdds_Publisher(pub), topic, &dw_qos, &listener_ex, DDS_PUBLICATION_MATCHED_STATUS);
    if (!dw) {
        fprintf(stderr, "FAIL: create_datawriter_ex() failed\n");
        return 1;
    }
    printf("Create writer for topic: HelloWorld\n");

    HelloWorldDataWriter writer;
    HelloWorldDataWriter_init(&writer, dw, ZIDL_XCDR1);

    /* Wait for a reliable reader to complete the AckNack/Heartbeat handshake
     * before writing anything -- the whole point of the extension. */
    for (int waited_ms = 0; !patomic_load(&state.reader_ready); waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= READER_READY_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: no reliable reader became ready within %ds\n", READER_READY_TIMEOUT_MS / 1000);
            return 1;
        }
        sleep_ms(POLL_PERIOD_MS);
    }

    for (int i = 0; i < SAMPLE_COUNT; i++) {
        HelloWorld sample;
        memset(&sample, 0, sizeof(sample));
        sample.count = i;
        strncpy(sample.message, "Hello world!", sizeof(sample.message) - 1);

        if (HelloWorldDataWriter_write(&writer, &sample, DDS_HANDLE_NIL) != 0) {
            fprintf(stderr, "FAIL: write() failed at count=%d\n", i);
            return 1;
        }
        printf("Publisher: wrote count=%d message=\"Hello world!\"\n", i);
    }

    /* Wait for the subscriber to tear its reader down (current_count back
     * to zero) before exiting -- proves the write actually made it and was
     * acknowledged as far as match bookkeeping is concerned. */
    for (int waited_ms = 0;
         !(patomic_load(&state.ever_matched) && patomic_load(&state.matched_current_count) == 0);
         waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= DRAIN_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: subscriber did not disconnect within %ds\n", DRAIN_TIMEOUT_MS / 1000);
            return 1;
        }
        sleep_ms(POLL_PERIOD_MS);
    }

    printf("Publisher: done.\n");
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
