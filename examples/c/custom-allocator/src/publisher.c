/*
 * Milestone 1 custom-allocator showcase: publishes SensorSample values over real UDP
 * DDS discovery, using a fixed-size static-pool allocator for every
 * allocation the factory and everything it creates makes (participant,
 * topic, publisher, writer, history cache) -- no libc malloc/free anywhere
 * in this process's steady-state publishing loop.
 */
#include "sensor_zzdds.h"
#include "zzdds_c.h"
#include "static_pool_allocator.h"
#include "noalloc_guard.h"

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

#define DOMAIN_ID 7
#define SAMPLE_COUNT 10
#define LOG_COUNT 5

static void check(DDS_ReturnCode_t rc, const char *what) {
    if (rc != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: %s (rc=%d)\n", what, (int)rc);
        exit(1);
    }
}

/* Statically buffered (not malloc'd) so stdio's own lazy buffer setup can
 * never trip the noalloc guard once armed below. */
static char g_stdout_buf[8192];

/* Wait (bounded) for discovery to match both writers to a reader; see the
 * comment before arming the guard below. */
#define MATCH_TIMEOUT_MS 10000
static int wait_writers_matched(DDS_DataWriter a, DDS_DataWriter b) {
    for (int waited = 0; waited < MATCH_TIMEOUT_MS; waited += 50) {
        DDS_PublicationMatchedStatus sa, sb;
        memset(&sa, 0, sizeof sa);
        memset(&sb, 0, sizeof sb);
        if (DDS_DataWriter_get_publication_matched_status(a, &sa) == DDS_RETCODE_OK &&
            DDS_DataWriter_get_publication_matched_status(b, &sb) == DDS_RETCODE_OK &&
            sa.current_count > 0 && sb.current_count > 0)
            return 1;
        sleep_ms(50);
    }
    return 0;
}

int main(void) {
    setvbuf(stdout, g_stdout_buf, _IOFBF, sizeof(g_stdout_buf));
    static_pool_allocator_reset();
    /* Routes zidl-cdr's own internal buffer growth (the CDR writer's
     * malloc/realloc-backed default) through the same static-pool allocator
     * used for entity bootstrap -- without this, the writer would still grow
     * its scratch buffer via libc realloc regardless of the factory
     * allocator. It's this application's responsibility to size the pool for
     * whatever it serializes. */
    zidl_cdr_set_allocator(&static_pool_allocator);

    /* Resolve+install zzdds.toml as the process-wide config BEFORE creating
     * any factory, through the same static-pool allocator everything else in
     * this process uses. Without this, zzdds_DomainParticipantFactory_create_with_allocator's
     * own ambient lazy-default resolution (config/process.zig's
     * getForNewFactory) would still route this one-time bootstrap step
     * through libc malloc regardless of the allocator passed to it -- see
     * this README's config-file section. */
    DDS_ReturnCode_t cfg_rc = zzdds_process_configure_from_file("zzdds.toml", &static_pool_allocator);
    if (cfg_rc != DDS_RETCODE_OK) {
        fprintf(stderr, "FAIL: zzdds_process_configure_from_file (rc=%d)\n", (int)cfg_rc);
        return 1;
    }

    zzdds_DomainParticipantFactory factory = zzdds_DomainParticipantFactory_create_with_allocator(&static_pool_allocator);
    if (factory == NULL) {
        fprintf(stderr, "FAIL: zzdds_DomainParticipantFactory_create_with_allocator returned NULL\n");
        return 1;
    }
    DDS_DomainParticipantFactory dds_factory = zzdds_DomainParticipantFactory_as_DDS_DomainParticipantFactory(factory);

    DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(dds_factory, DOMAIN_ID, NULL, NULL, 0);
    if (!dp) {
        fprintf(stderr, "FAIL: create_participant returned NULL\n");
        return 1;
    }

    check(SensorSampleTypeSupport_register(dp, "SensorSample"),
          "register_type_support");

    DDS_Topic topic = DDS_DomainParticipant_create_topic(dp, "SensorTopic", "SensorSample", NULL, NULL, 0);
    if (!topic) {
        fprintf(stderr, "FAIL: create_topic returned NULL\n");
        return 1;
    }


    DDS_Publisher pub = DDS_DomainParticipant_create_publisher(dp, NULL, NULL, 0);
    if (!pub) {
        fprintf(stderr, "FAIL: create_publisher returned NULL\n");
        return 1;
    }

    DDS_DataWriter dw = DDS_Publisher_create_datawriter(pub, topic, NULL, NULL, 0);
    if (!dw) {
        fprintf(stderr, "FAIL: create_datawriter returned NULL\n");
        return 1;
    }

    SensorSampleDataWriter typed_writer;
    SensorSampleDataWriter_init(&typed_writer, dw, ZIDL_XCDR1);

    /* Milestone 2: SensorLog has an unbounded string and sequence -- writing
     * it needs no heap at all (the fields just point at this process's own
     * stack data), but it exercises the writer's CDR encoding of unbounded
     * fields on the wire, which the subscriber's decode side (Phase 2's
     * zidl_cdr allocator injection) then has to handle. */
    check(SensorLogTypeSupport_register(dp, "SensorLog"),
          "register_type_support (SensorLog)");

    DDS_Topic log_topic = DDS_DomainParticipant_create_topic(dp, "SensorLogTopic", "SensorLog", NULL, NULL, 0);
    if (!log_topic) {
        fprintf(stderr, "FAIL: create_topic (SensorLog) returned NULL\n");
        return 1;
    }

    DDS_DataWriter log_dw = DDS_Publisher_create_datawriter(pub, log_topic, NULL, NULL, 0);
    if (!log_dw) {
        fprintf(stderr, "FAIL: create_datawriter (SensorLog) returned NULL\n");
        return 1;
    }

    SensorLogDataWriter log_writer;
    SensorLogDataWriter_init(&log_writer, log_dw, ZIDL_XCDR1);

    printf("publisher: writing %d samples on domain %d...\n", SAMPLE_COUNT, DOMAIN_ID);

    /* Wait for discovery to match a reader to both writers before writing --
     * best-effort QoS (the default) drops samples with no matched reader --
     * and before arming the guard: matching a newly discovered
     * remote participant spawns a heartbeat thread via std.Thread.spawn,
     * whose bookkeeping allocation Zig's own stdlib hardcodes to
     * std.heap.c_allocator on the libc/pthread backend (SpawnConfig.allocator
     * is silently ignored there) -- a one-time, bounded, per-newly-matched-peer
     * cost, not a per-sample hot-path one, so it belongs before arming. A
     * fixed delay could arm before a slow discovery finished. */
    if (wait_writers_matched(dw, log_dw)) {
        /* All one-time/discovery-adjacent allocation is done -- arm the guard
         * so any further malloc/calloc/realloc/free aborts the process. */
        noalloc_guard_try_arm();
    } else {
        /* A match arriving later would trip an armed guard, so leave it off. */
        fprintf(stderr, "publisher: no reader matched within %d ms -- writing anyway, guard not armed\n", MATCH_TIMEOUT_MS);
    }

    for (int i = 0; i < SAMPLE_COUNT; i++) {
        SensorSample sample;
        memset(&sample, 0, sizeof(sample));
        sample.sensor_id = 42;
        sample.timestamp_ms = (unsigned long long)i * 1000ULL;
        sample.temperature_c = 20.0 + (double)i * 0.5;
        snprintf(sample.label, sizeof(sample.label), "sensor-%d", i);

        check(SensorSampleDataWriter_write(&typed_writer, &sample, DDS_HANDLE_NIL), "DataWriter_write");
        printf("  wrote sample %d: temp=%.1fC label=%s\n", i, sample.temperature_c, sample.label);
        sleep_ms(200);
    }

    printf("publisher: writing %d log samples...\n", LOG_COUNT);
    for (int i = 0; i < LOG_COUNT; i++) {
        char message[64];
        snprintf(message, sizeof(message), "sensor 42 reading batch #%d", i);

        double readings_buf[3] = { 20.0 + i, 21.0 + i, 22.0 + i };

        SensorLog log_sample;
        log_sample.sensor_id = 42;
        log_sample.log_message = message;
        log_sample.readings._buffer = readings_buf;
        log_sample.readings._length = 3;
        log_sample.readings._maximum = 3;
        log_sample.readings._release = false;

        check(SensorLogDataWriter_write(&log_writer, &log_sample, DDS_HANDLE_NIL), "SensorLogDataWriter_write");
        printf("  wrote log %d: %s\n", i, message);
        sleep_ms(200);
    }

    /* Give the last samples time to actually go out over the wire before
     * tearing everything down. */
    sleep_ms(1000);

    noalloc_guard_try_disarm();
    /* Flush the buffered sample log before shutdown so a teardown timeout
     * (notably on Windows CI) retains the last completed application phase. */
    printf("publisher: destroying factory...\n");
    fflush(stdout);
    zzdds_DomainParticipantFactory_release(factory);
    printf("publisher: done\n");
    return 0;
}
