/*
 * c/shmem-payloads -- subscriber. See publisher.c's header comment for the
 * scenario.
 *
 * Checks every byte of every frame it gets: frame seq's byte i is
 * (seq + i) % 251. Modes:
 *   (default)  takes frames 0..n-1.
 *   --late     joins mid-stream: takes at least LATE_MIN frames, the last of
 *              them n-1.
 *   --hold K   reads (not takes) K frames, keeping them in its cache (and so
 *              their chunks in the writer's segment), and waits to be killed.
 *   --outlive  reads (not takes) all n frames, waits for their writer to be
 *              gone, then takes them and checks them again: the dead
 *              writer's segment stays mapped while they are held.
 * -b makes the reader best-effort.
 *
 * Required stdout markers: "Create reader for topic: PayloadFrame", "Subscriber:
 * ready.", "Subscriber: received seq=... intact.", "Subscriber: done."
 * (--hold: "Subscriber: holding K frames."; --outlive also: "Subscriber:
 * holding n frames.", "Subscriber: the writer is gone.", "Subscriber: took n
 * frames intact after the writer died."). Any failure path prints a line
 * starting "FAIL:" and exits nonzero.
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
#define LATE_MIN 10
#define BATCH 64
#define RECEIVE_TIMEOUT_MS 60000
#define HOLD_TIMEOUT_MS 120000
#define POLL_PERIOD_MS 20

enum mode { MODE_NORMAL, MODE_LATE, MODE_HOLD, MODE_OUTLIVE };

static uint8_t *pattern;
static int count = 20;
static char *seen;
static int seen_n = 0;
static int last_seq = -1;

static int reader_matched(DDS_DataReader dr) {
    DDS_SubscriptionMatchedStatus status;
    memset(&status, 0, sizeof(status));
    return DDS_DataReader_get_subscription_matched_status(dr, &status) == DDS_RETCODE_OK ? status.current_count : -1;
}

/* Exits unless `frame` is its seq's frame, byte for byte. */
static void check(const PayloadFrame *frame) {
    if (frame->seq < 0 || frame->seq >= count) {
        fprintf(stderr, "FAIL: unexpected seq=%d\n", frame->seq);
        exit(1);
    }
    if (frame->data._length != FRAME_BYTES) {
        fprintf(stderr, "FAIL: seq=%d is %u bytes, not %u\n", frame->seq, frame->data._length, FRAME_BYTES);
        exit(1);
    }
    if (memcmp(frame->data._buffer, pattern + frame->seq % 251, FRAME_BYTES) != 0) {
        fprintf(stderr, "FAIL: seq=%d differs from its pattern\n", frame->seq);
        exit(1);
    }
}

static void add(int seq) {
    last_seq = seq;
    if (seen[seq]) return;
    seen[seq] = 1;
    seen_n++;
    printf("Subscriber: received seq=%d intact.\n", seq);
    fflush(stdout);
}

/* Checks every frame not yet read (with `take`, every frame, taken), adding
 * each seq. Returns how many it checked. */
static int poll_frames(PayloadFrameDataReader *reader, int take) {
    static PayloadFrame values[BATCH];
    static DDS_SampleInfo infos[BATCH];
    const uint32_t ss = take ? DDS_ANY_SAMPLE_STATE : DDS_NOT_READ_SAMPLE_STATE;
    int n = take ? PayloadFrameDataReader_take_n(reader, values, infos, BATCH, ss, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE)
                 : PayloadFrameDataReader_read_n(reader, values, infos, BATCH, ss, DDS_ANY_VIEW_STATE, DDS_ANY_INSTANCE_STATE);
    if (n < 0) n = 0;
    int checked = 0;
    for (int i = 0; i < n; i++) {
        if (infos[i].valid_data) {
            check(&values[i]);
            add(values[i].seq);
            checked++;
        }
        PayloadFrame_free(&values[i]);
    }
    return checked;
}

int main(int argc, char **argv) {
    uint32_t domain_id = 0;
    int best_effort = 0, hold = 5;
    enum mode mode = MODE_NORMAL;
    for (int i = 1; i < argc; i++) {
        if ((strcmp(argv[i], "-d") == 0 || strcmp(argv[i], "--domain") == 0) && i + 1 < argc) domain_id = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "-n") == 0 && i + 1 < argc) count = atoi(argv[++i]);
        else if (strcmp(argv[i], "-b") == 0) best_effort = 1;
        else if (strcmp(argv[i], "--late") == 0) mode = MODE_LATE;
        else if (strcmp(argv[i], "--hold") == 0 && i + 1 < argc) {
            mode = MODE_HOLD;
            hold = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--outlive") == 0) mode = MODE_OUTLIVE;
    }

    pattern = (uint8_t *)malloc(FRAME_BYTES + 251);
    seen = (char *)calloc((size_t)count, 1);
    if (!pattern || !seen) {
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
    DDS_Subscriber sub = DDS_DomainParticipant_create_subscriber(dp, NULL, NULL, 0);
    if (!sub) {
        fprintf(stderr, "FAIL: create_subscriber() failed\n");
        return 1;
    }
    DDS_DataReaderQos dr_qos;
    DDS_Subscriber_get_default_datareader_qos(sub, &dr_qos);
    dr_qos.reliability.kind = best_effort ? DDS_ReliabilityQosPolicyKind_BEST_EFFORT_RELIABILITY_QOS : DDS_ReliabilityQosPolicyKind_RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = DDS_HistoryQosPolicyKind_KEEP_ALL_HISTORY_QOS;
    DDS_DataReader dr = DDS_Subscriber_create_datareader(sub, zzdds_topic_as_description(topic), &dr_qos, NULL, 0);
    if (!dr) {
        fprintf(stderr, "FAIL: create_datareader() failed\n");
        return 1;
    }
    printf("Create reader for topic: PayloadFrame\n");
    printf("Subscriber: ready.\n");
    fflush(stdout);
    PayloadFrameDataReader reader;
    PayloadFrameDataReader_init(&reader, dr);

    const int want = mode == MODE_LATE ? LATE_MIN : mode == MODE_HOLD ? hold : count;
    const int take = mode == MODE_NORMAL || mode == MODE_LATE;
    for (int waited_ms = 0; seen_n < want || (mode == MODE_LATE && last_seq != count - 1); waited_ms += POLL_PERIOD_MS) {
        if (waited_ms >= RECEIVE_TIMEOUT_MS) {
            fprintf(stderr, "FAIL: received %d/%d frames within %ds (matched: %d)\n", seen_n, want, RECEIVE_TIMEOUT_MS / 1000, reader_matched(dr));
            return 1;
        }
        poll_frames(&reader, take);
        sleep_ms(POLL_PERIOD_MS);
    }

    if (mode == MODE_HOLD) {
        printf("Subscriber: holding %d frames.\n", seen_n);
        fflush(stdout);
        sleep_ms(HOLD_TIMEOUT_MS);
        fprintf(stderr, "FAIL: not killed within %ds\n", HOLD_TIMEOUT_MS / 1000);
        return 1;
    }
    if (mode == MODE_OUTLIVE) {
        printf("Subscriber: holding %d frames.\n", seen_n);
        fflush(stdout);
        /* Its participant's lease expires: unmatched, while this reader still
         * holds its frames in the dead writer's segment. */
        for (int waited_ms = 0; reader_matched(dr) != 0; waited_ms += POLL_PERIOD_MS) {
            if (waited_ms >= RECEIVE_TIMEOUT_MS) {
                fprintf(stderr, "FAIL: the writer was still matched after %ds\n", RECEIVE_TIMEOUT_MS / 1000);
                return 1;
            }
            sleep_ms(POLL_PERIOD_MS);
        }
        printf("Subscriber: the writer is gone.\n");
        fflush(stdout);
        const int held = seen_n;
        memset(seen, 0, (size_t)count);
        seen_n = 0;
        poll_frames(&reader, 1);
        if (seen_n != held) {
            fprintf(stderr, "FAIL: took %d of the %d frames held\n", seen_n, held);
            return 1;
        }
        printf("Subscriber: took %d frames intact after the writer died.\n", seen_n);
        fflush(stdout);
    }

    printf("Subscriber: done.\n");
    fflush(stdout);
    free(seen);
    free(pattern);
    zzdds_DomainParticipantFactory_release(factory);
    return 0;
}
