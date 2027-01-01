// Filter benchmarks (docs/design/dynamic-data.md, section 6), from C++: the
// generated getter against the type's TypeObjects, over samples with a small
// and a large member skipped before the target, matching and rejected by the
// filter's first comparison. Each run also checks that the TypeObject path
// calls no generated getter. `--quick` runs few iterations, for the checks
// alone. Run by `zig build bench-filter -Dcpp-binding=true`.

#include "bench_filter_zzdds.hpp"
#include "zidl_cdr.h"
#include "zzdds_c.h"

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#define CHECK(cond)                                                                                      \
    do {                                                                                                 \
        if (!(cond)) {                                                                                   \
            std::fprintf(stderr, "bench-filter cpp: check failed: %s (%s:%d)\n", #cond, __FILE__, __LINE__); \
            std::exit(1);                                                                                \
        }                                                                                                \
    } while (0)

namespace {

constexpr size_t large_skip = 4096;

// Calls of the generated getters, which the TypeObject path must not make.
unsigned long generated_calls = 0;

template <typename T, bool (*Get)(const uint8_t *, size_t, const char *, size_t, zzdds_filter_value *, uint8_t *, size_t),
          bool (*Gets)(void *, const uint8_t *, size_t, zzdds_filter_field *, size_t),
          int (*Process)(const uint8_t *, size_t, int, uint8_t[16]),
          int (*Serialize)(ZidlCdrWriter *, const T *)>
struct Counted {
    static bool get(const uint8_t *p, size_t n, const char *f, size_t fl, zzdds_filter_value *o, uint8_t *s, size_t sl) {
        generated_calls++;
        return Get(p, n, f, fl, o, s, sl);
    }
    static bool gets(void *c, const uint8_t *p, size_t n, zzdds_filter_field *fs, size_t fc) {
        generated_calls++;
        return Gets(c, p, n, fs, fc);
    }
    static void reg(DDS_DomainParticipant dp, const char *name) {
        CHECK(zzdds_register_type_support_checked_batch(dp, name, Process, 0, get, gets) == 0);
        CHECK(zzdds_register_type_metadata(dp, name, T::_xtypes::type_information, sizeof T::_xtypes::type_information,
                                           T::_xtypes::type_objects, sizeof T::_xtypes::type_objects) == DDS_RETCODE_OK);
    }
    static int payload(ZidlCdrWriter *w, const void *v) {
        int rc = zidl_cdr_write_encap_kind(w, ZIDL_EXT_APPENDABLE);
        return rc ? rc : Serialize(w, static_cast<const T *>(v));
    }
    static std::vector<uint8_t> encode(const T &v) {
        uint8_t *bytes = nullptr;
        size_t len = 0;
        CHECK(zidl_cdr_serialize_alloc(ZIDL_XCDR2, ZIDL_CDR_LE, payload, &v, &bytes, &len) == 0);
        std::vector<uint8_t> out(bytes, bytes + len);
        std::free(bytes);
        return out;
    }
};

using SmallT = Counted<BenchFilter::Small, BenchFilter_Small_get_field_from_cdr, BenchFilter_Small_get_fields_from_cdr,
                       BenchFilter_Small_process_sample_from_cdr, BenchFilter_Small_serialize>;
using LargeT = Counted<BenchFilter::Large, BenchFilter_Large_get_field_from_cdr, BenchFilter_Large_get_fields_from_cdr,
                       BenchFilter_Large_process_sample_from_cdr, BenchFilter_Large_serialize>;

// Median nanoseconds per match of `rounds` rounds of `iters`, after one
// untimed round.
double time_filter(const zzdds_cdr_filter *f, const std::vector<uint8_t> &p, bool expect, int rounds, int iters) {
    std::vector<double> per;
    for (int i = 0; i < iters; i++) (void)zzdds_cdr_filter_match(f, p.data(), p.size());
    for (int r = 0; r < rounds; r++) {
        int passed = 0;
        auto t0 = std::chrono::steady_clock::now();
        for (int i = 0; i < iters; i++) passed += zzdds_cdr_filter_match(f, p.data(), p.size());
        std::chrono::duration<double, std::nano> dt = std::chrono::steady_clock::now() - t0;
        per.push_back(dt.count() / iters);
        CHECK(passed == (expect ? iters : 0));
    }
    std::sort(per.begin(), per.end());
    return per[per.size() / 2];
}

} // namespace

int main(int argc, char **argv) {
    const bool quick = argc > 1 && std::strcmp(argv[1], "--quick") == 0;
    const int rounds = quick ? 3 : 15;
    const int iters = quick ? 20 : 20000;
    const char *base = std::getenv("ZZDDS_TEST_DOMAIN_BASE");
    const DDS_DomainId_t domain = base ? static_cast<DDS_DomainId_t>(std::strtoul(base, nullptr, 10)) : 99;

    zzdds_DomainParticipantFactory factory = zzdds_DomainParticipantFactory_create();
    CHECK(factory != nullptr);
    DDS_DomainParticipantFactory dds_factory = zzdds_DomainParticipantFactory_as_DDS_DomainParticipantFactory(factory);
    DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(dds_factory, domain, nullptr, nullptr, 0);
    CHECK(dp != nullptr);

    BenchFilter::Large large_in{};
    large_in.a = 1;
    large_in.filler.assign(large_skip, 0x5a);
    large_in.target = 7;
    BenchFilter::Large large_out = large_in;
    large_out.a = 2;
    BenchFilter::Small small_in{};
    small_in.a = 1;
    small_in.filler = 2;
    small_in.target = 7;
    BenchFilter::Small small_out = small_in;
    small_out.a = 2;

    struct Case {
        const char *label;
        int type;
        std::vector<uint8_t> payload;
        bool expect;
    };
    const Case cases[4] = {
        { "small skip, match", 0, SmallT::encode(small_in), true },
        { "small skip, early reject", 0, SmallT::encode(small_out), false },
        { "large skip, match", 1, LargeT::encode(large_in), true },
        { "large skip, early reject", 1, LargeT::encode(large_out), false },
    };
    const int access[2] = { ZZDDS_FIELD_ACCESS_GENERATED, ZZDDS_FIELD_ACCESS_DYNAMIC };
    const char *suffix[2] = { "generated", "dynamic" };

    // One registration of each type for each access, under its own name.
    zzdds_cdr_filter *filters[2][2];
    for (int t = 0; t < 2; t++) {
        for (int a = 0; a < 2; a++) {
            const std::string name = std::string(t ? "BenchFilter::Large/" : "BenchFilter::Small/") + suffix[a];
            const std::string topic = "BenchFilter" + std::to_string(t) + suffix[a];
            (t ? LargeT::reg : SmallT::reg)(dp, name.c_str());
            CHECK(zzdds_set_type_field_access(dp, name.c_str(), access[a]) == DDS_RETCODE_OK);
            DDS_Topic tp = DDS_DomainParticipant_create_topic(dp, topic.c_str(), name.c_str(), nullptr, nullptr, 0);
            CHECK(tp != nullptr);
            DDS_ContentFilteredTopic cft = DDS_DomainParticipant_create_contentfilteredtopic(dp, (topic + "Cft").c_str(), tp, "a = 1 AND target = 7", nullptr);
            CHECK(cft != nullptr);
            filters[t][a] = zzdds_cdr_filter_create(cft);
            CHECK(filters[t][a] != nullptr);
        }
    }

    int view_wins = 0;
    for (const Case &c : cases) {
        double ns[2];
        for (int a = 0; a < 2; a++) {
            generated_calls = 0;
            ns[a] = time_filter(filters[c.type][a], c.payload, c.expect, rounds, iters);
            if (access[a] == ZZDDS_FIELD_ACCESS_DYNAMIC) CHECK(generated_calls == 0);
            else CHECK(generated_calls > 0);
        }
        if (ns[1] < ns[0]) view_wins++;
        std::printf("bench-filter cpp: %-26s generated %8.1f ns  dynamic %8.1f ns\n", c.label, ns[0], ns[1]);
    }
    std::printf("bench-filter cpp: the view is faster in %d of 4 cases: auto %s%s\n", view_wins,
                view_wins == 4 ? "reads through the view" : "keeps the generated getter",
                quick ? " (quick run: timings not meaningful)" : "");

    for (auto &row : filters)
        for (zzdds_cdr_filter *f : row) zzdds_cdr_filter_delete(f);
    CHECK(DDS_DomainParticipant_delete_contained_entities(dp) == DDS_RETCODE_OK);
    CHECK(DDS_DomainParticipantFactory_delete_participant(dds_factory, dp) == DDS_RETCODE_OK);
    zzdds_DomainParticipantFactory_release(factory);
    return 0;
}
