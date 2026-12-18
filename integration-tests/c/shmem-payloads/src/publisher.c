/*
 * c/shmem-payloads -- publisher.
 *
 * The scenario: large samples between processes on one host, sent by
 * reference through the writer participant's shared-memory payload segment
 * (docs/design/shmem-payload-segments.md), with each participant's
 * zzdds.toml (written by the runner, interop/shmem_payloads_cross_binding_
 * test.py) enabling shared memory and payloads by reference. A frame is
 * FRAME_BYTES, its byte i being (seq + i) % 251, so a reader can check every
 * byte: a reference resolved to the wrong chunk, offset or generation shows.
 *
 * Writes -n frames (default 20), one every --period-ms (default 20), once a
 * reader has matched and had a second to settle (it claims its entry in this
 * participant's segment when it matches this writer). Then it waits for its
 * readers to leave -- a killed reader's match lasts until its lease expires
 * -- or, with --hang, to be killed while its readers hold its frames. -b
 * makes the writer best-effort.
 *
 * A reference that can't be had falls back to inline and leaves the data the
 * same, so only the Zig port (which can read the participant's counters)
 * asserts that frames went by reference; this one checks what any
 * application sees.
 *
 * Required stdout markers: "Create writer for topic: PayloadFrame", "Publisher:
 * wrote seq=", "Publisher: done." (or, with --hang, "Publisher: wrote all;
 * waiting to be killed."). Any failure path prints a line starting "FAIL:"
 * and exits nonzero.
 */
#include "payload_frame_zzdds.h"
#include "zzdds_c.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
static void sleep_ms(int ms) { Sleep((DWORD)ms); }
#else
#include <unistd.h>
static void sleep_ms(int ms) { usleep((useconds_t)ms * 1000); }
#endif

#define FRAME_BYTES (256u * 1024u)
#define MATCH_TIMEOUT_MS 30000
#define SETTLE_MS 1000
#define DRAIN_TIMEOUT_MS 60000
#define HANG_TIMEOUT_MS 120000
#define POLL_PERIOD_MS 20

static int writer_matched(DDS_DataWriter dw) {
    DDS_PublicationMatchedStatus status;
    memset(&status, 0, sizeof(status));
    return DDS_DataWriter_get_publication_matched_status(dw, &status) == DDS_RETCODE_OK ? status.current_count : -1;
}

int main(int argc, char **argv) {
    uint32_t domain_id = 0;
    int count = 20, period_ms = 20, best_effort = 0, hang = 0;
    for (int i = 1; i < argc; i++) {
        if ((strcmp(argv[i], "-d") == 0 || strcmp(argv[i], "--domain") == 0) && i + 1 < argc) domain_id = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "-n") == 0 && i + 1 < argc) count = atoi(argv[++i]);
        else if (strcmp(argv[i], "--period-ms") == 0 && i + 1 < argc) period_ms = atoi(argv[++i]);
        else if (strcmp(argv[i], "-b") == 0) best_effort = 1;
        else if (strcmp(argv[i], "--hang") == 0) hang = 1;
    }

    /* PayloadFrame seq is FRAME_BYTES of this, from seq % 251 on. */
    uint8_t *pattern = (uint8_t *)malloc(FRAME_BYTES + 251);
    if (!pattern) {
        fprintf(stderr, "FAIL: out of memory\n");
        return 1;
    }
    for (uint32_t i = 0; i < FRAME_BYTES + 251; i++) pattern[i] = (uint8_t)(i % 251);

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
    if (PayloadFrameTypeSupport_register(dp, "PayloadFrame") != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: register_type_support failed\n");
        return 1;
    }
    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "PayloadFrame", "PayloadFrame", NULL, NULL, 0);
    if (!topic) {
        fprintf(stderr, "FAIL: create_topic() failed\n");
        return 1;
    }
    DDS_Publisher pub = DDS_DomainParticipant_create_publisher(dp, NULL, NULL, 0);
    if (!pub) {
        fprintf(stderr, "FAIL: create_publisher() failed\n");
        return 1;
    }

    DDS_DataWriterQos dw_qos;
    DDS_Publisher_get_default_datawriter_qos(pub, &dw_qos);
    dw_qos.reliability.kind = best_effort ? DDS_ReliabilityQosPolicyKind_BEST_EFFORT_RELIABILITY_QOS : DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;
    DDS_DataWriter dw = DDS_Publisher_create_datawriter(pub, topic, &dw_qos, NULL, 0);
    if (!dw) {
        fprintf(stderr, "FAIL: create_datawriter() failed\n");
        return 1;
    }
    printf("Create writer for topic: PayloadFrame\n");
    fflush(stdout);
    PayloadFrameDataWriter writer;
    PayloadFrameDataWriter_init(&writer, dw, ZIDL_XCDR1);

    for (int waited_ms = 0; writer_matched(dw) < 1; waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= MATCH_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: no reader matched within %ds\n", MATCH_TIMEOUT_MS / 1000);
            return 1;
        }
        sleep_ms(POLL_PERIOD_MS);
    }
    sleep_ms(SETTLE_MS);

    for (int seq = 0; seq < count; seq++) {
        PayloadFrame frame;
        memset(&frame, 0, sizeof(frame));
        frame.seq = seq;
        frame.data._buffer = pattern + seq % 251;
        frame.data._length = FRAME_BYTES;
        frame.data._maximum = FRAME_BYTES;
        if (PayloadFrameDataWriter_write(&writer, &frame, DDS_HANDLE_NIL) != DDS_RETCODE_OK) {
            fprintf(stderr, "FAIL: write() failed at seq=%d\n", seq);
            return 1;
        }
        printf("Publisher: wrote seq=%d\n", seq);
        fflush(stdout);
        if (period_ms > 0) sleep_ms(period_ms);
    }

    if (hang) {
        printf("Publisher: wrote all; waiting to be killed.\n");
        fflush(stdout);
        sleep_ms(HANG_TIMEOUT_MS);
        fprintf(stderr, "FAIL: not killed within %ds\n", HANG_TIMEOUT_MS / 1000);
        return 1;
    }

    for (int waited_ms = 0; writer_matched(dw) != 0; waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= DRAIN_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: readers did not leave within %ds (matched: %d)\n", DRAIN_TIMEOUT_MS / 1000, writer_matched(dw));
            return 1;
        }
        sleep_ms(POLL_PERIOD_MS);
    }
    printf("Publisher: done.\n");
    fflush(stdout);
    free(pattern);
    zzdds_DomainParticipantFactory_release(factory);
    return 0;
}
