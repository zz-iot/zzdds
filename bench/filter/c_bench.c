/* Filter benchmarks (docs/design/dynamic-data.md, section 6), from C: the
 * generated getter against the type's TypeObjects, over samples with a small
 * and a large member skipped before the target, matching and rejected by the
 * filter's first comparison. Each run also checks that the TypeObject path
 * calls no generated getter. `--quick` runs few iterations, for the checks
 * alone. Run by `zig build bench-filter -Dc-binding=true`. */

#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "bench_filter_zzdds.h"
#include "zidl_cdr.h"
#include "zzdds_c.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
static double now_ns(void) {
    LARGE_INTEGER f, t;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&t);
    return (double)t.QuadPart * 1e9 / (double)f.QuadPart;
}
#else
#include <time.h>
static double now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1e9 + (double)ts.tv_nsec;
}
#endif

#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "bench-filter c: check failed: %s (%s:%d)\n", #cond, __FILE__, __LINE__); \
            exit(1);                                                         \
        }                                                                    \
    } while (0)

#define LARGE_SKIP 4096
#define MAX_ROUNDS 15

/* Calls of the generated getters, which the TypeObject path must not make. */
static unsigned long generated_calls;

#define COUNTED(T)                                                                                          \
    static bool T##_counted_get(const uint8_t *p, size_t n, const char *f, size_t fl, zzdds_filter_value *o, \
                                uint8_t *s, size_t sl) {                                                    \
        generated_calls++;                                                                                  \
        return T##_get_field_from_cdr(p, n, f, fl, o, s, sl);                                               \
    }                                                                                                       \
    static bool T##_counted_gets(void *c, const uint8_t *p, size_t n, zzdds_filter_field *fs, size_t fc) {  \
        generated_calls++;                                                                                  \
        return T##_get_fields_from_cdr(c, p, n, fs, fc);                                                    \
    }                                                                                                       \
    static void T##_register(DDS_DomainParticipant dp, const char *name) {                                  \
        CHECK(zzdds_register_type_support_checked_batch(dp, name, T##_process_sample_from_cdr, 0,           \
                                                        T##_counted_get, T##_counted_gets) == 0);           \
        CHECK(zzdds_register_type_metadata(dp, name, T##_type_information, sizeof T##_type_information,     \
                                           T##_type_objects, sizeof T##_type_objects) == DDS_RETCODE_OK);   \
    }

COUNTED(BenchFilter_Small)
COUNTED(BenchFilter_Large)

typedef int (*serialize_fn)(ZidlCdrWriter *, const void *);
static int small_payload(ZidlCdrWriter *w, const void *v) {
    int rc = zidl_cdr_write_encap_kind(w, ZIDL_EXT_APPENDABLE);
    return rc ? rc : BenchFilter_Small_serialize(w, (const BenchFilter_Small *)v);
}
static int large_payload(ZidlCdrWriter *w, const void *v) {
    int rc = zidl_cdr_write_encap_kind(w, ZIDL_EXT_APPENDABLE);
    return rc ? rc : BenchFilter_Large_serialize(w, (const BenchFilter_Large *)v);
}

static int cmp_double(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

/* Median nanoseconds per match of `rounds` rounds of `iters`, after one
 * untimed round. */
static double time_filter(const zzdds_cdr_filter *f, const uint8_t *p, size_t n, bool expect, int rounds, int iters) {
    double per[MAX_ROUNDS];
    for (int i = 0; i < iters; i++) (void)zzdds_cdr_filter_match(f, p, n); /* warm up */
    for (int r = 0; r < rounds; r++) {
        int passed = 0;
        double t0 = now_ns();
        for (int i = 0; i < iters; i++) passed += zzdds_cdr_filter_match(f, p, n);
        per[r] = (now_ns() - t0) / iters;
        CHECK(passed == (expect ? iters : 0));
    }
    qsort(per, (size_t)rounds, sizeof per[0], cmp_double);
    return per[rounds / 2];
}

int main(int argc, char **argv) {
    const bool quick = argc > 1 && strcmp(argv[1], "--quick") == 0;
    const int rounds = quick ? 3 : MAX_ROUNDS;
    const int iters = quick ? 20 : 20000;
    const char *base = getenv("ZZDDS_TEST_DOMAIN_BASE");
    const DDS_DomainId_t domain = base ? (DDS_DomainId_t)strtoul(base, NULL, 10) : 99;

    zzdds_DomainParticipantFactory factory = zzdds_DomainParticipantFactory_create();
    CHECK(factory != NULL);
    DDS_DomainParticipantFactory dds_factory = zzdds_DomainParticipantFactory_as_DDS_DomainParticipantFactory(factory);
    DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(dds_factory, domain, NULL, NULL, 0);
    CHECK(dp != NULL);

    static uint8_t blob[LARGE_SKIP];
    memset(blob, 0x5a, sizeof blob);
    BenchFilter_Small small_in = { 1, 2, 7 }, small_out = { 2, 2, 7 };
    BenchFilter_Large large_in = { 1, { LARGE_SKIP, LARGE_SKIP, blob, false }, 7 };
    BenchFilter_Large large_out = large_in;
    large_out.a = 2;

    struct {
        const char *label;
        const char *type;
        void (*reg)(DDS_DomainParticipant, const char *);
        serialize_fn ser;
        const void *value;
        bool expect;
    } cases[4] = {
        { "small skip, match", "BenchFilter::Small", BenchFilter_Small_register, small_payload, &small_in, true },
        { "small skip, early reject", "BenchFilter::Small", BenchFilter_Small_register, small_payload, &small_out, false },
        { "large skip, match", "BenchFilter::Large", BenchFilter_Large_register, large_payload, &large_in, true },
        { "large skip, early reject", "BenchFilter::Large", BenchFilter_Large_register, large_payload, &large_out, false },
    };
    static const int access[2] = { ZZDDS_FIELD_ACCESS_GENERATED, ZZDDS_FIELD_ACCESS_DYNAMIC };
    static const char *suffix[2] = { "generated", "dynamic" };

    /* One registration of each type for each access, under its own name. */
    zzdds_cdr_filter *filters[2][2];
    for (int t = 0; t < 2; t++) {
        for (int a = 0; a < 2; a++) {
            char name[64], topic[64];
            snprintf(name, sizeof name, "%s/%s", cases[t * 2].type, suffix[a]);
            snprintf(topic, sizeof topic, "BenchFilter%d%s", t, suffix[a]);
            cases[t * 2].reg(dp, name);
            CHECK(zzdds_set_type_field_access(dp, name, access[a]) == DDS_RETCODE_OK);
            DDS_Topic tp = DDS_DomainParticipant_create_topic(dp, topic, name, NULL, NULL, 0);
            CHECK(tp != NULL);
            strcat(topic, "Cft");
            DDS_ContentFilteredTopic cft = DDS_DomainParticipant_create_contentfilteredtopic(dp, topic, tp, "a = 1 AND target = 7", NULL);
            CHECK(cft != NULL);
            filters[t][a] = zzdds_cdr_filter_create(cft);
            CHECK(filters[t][a] != NULL);
        }
    }

    int view_wins = 0;
    for (int c = 0; c < 4; c++) {
        uint8_t *payload = NULL;
        size_t len = 0;
        CHECK(zidl_cdr_serialize_alloc(ZIDL_XCDR2, ZIDL_CDR_LE, cases[c].ser, cases[c].value, &payload, &len) == 0);
        double ns[2];
        for (int a = 0; a < 2; a++) {
            generated_calls = 0;
            ns[a] = time_filter(filters[c / 2][a], payload, len, cases[c].expect, rounds, iters);
            if (access[a] == ZZDDS_FIELD_ACCESS_DYNAMIC) CHECK(generated_calls == 0);
            else CHECK(generated_calls > 0);
        }
        if (ns[1] < ns[0]) view_wins++;
        printf("bench-filter c: %-26s generated %8.1f ns  dynamic %8.1f ns\n", cases[c].label, ns[0], ns[1]);
        free(payload);
    }
    printf("bench-filter c: the view is faster in %d of 4 cases: auto %s%s\n", view_wins,
           view_wins == 4 ? "reads through the view" : "keeps the generated getter",
           quick ? " (quick run: timings not meaningful)" : "");

    for (int t = 0; t < 2; t++)
        for (int a = 0; a < 2; a++) zzdds_cdr_filter_delete(filters[t][a]);
    CHECK(DDS_DomainParticipant_delete_contained_entities(dp) == DDS_RETCODE_OK);
    CHECK(DDS_DomainParticipantFactory_delete_participant(dds_factory, dp) == DDS_RETCODE_OK);
    zzdds_DomainParticipantFactory_release(factory);
    return 0;
}
