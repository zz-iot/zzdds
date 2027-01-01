// Filter benchmarks (docs/design/dynamic-data.md, section 6), from Java: the
// generated getter against the type's TypeObjects, over samples with a small
// and a large member skipped before the target, matching and rejected by the
// filter's first comparison. Each run also checks that the TypeObject path
// calls no generated getter. `--quick` runs few iterations, for the checks
// alone. Run by `zig build bench-filter -Djava-binding=true`.

import io.zzdds.dcps.Dcps;
import io.zzdds.runtime.ZzddsRuntime;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

public class JavaBench {
    static final int LARGE_SKIP = 4096;
    static final String EXPRESSION = "a = 1 AND target = 7";

    static void check(boolean cond, String msg) {
        if (!cond) {
            System.err.println("bench-filter java: check failed: " + msg);
            System.exit(1);
        }
    }

    /** Calls of the generated getters, which the TypeObject path must not make. */
    static long generatedCalls = 0;

    /** BenchFilter::Small's generated support, counted. */
    public static class CountedSmall {
        public static final boolean HAS_KEY = false;
        public static byte[] processSampleFromCdr(byte[] p, boolean keyOnly) { return BenchFilter_SmallTypeSupport.processSampleFromCdr(p, keyOnly); }
        public static Object getFieldFromCdr(byte[] p, String f) { generatedCalls++; return BenchFilter_SmallTypeSupport.getFieldFromCdr(p, f); }
        public static Object[] getFieldsFromCdr(byte[] p, String[] n) { generatedCalls++; return BenchFilter_SmallTypeSupport.getFieldsFromCdr(p, n); }
    }

    /** BenchFilter::Large's generated support, counted. */
    public static class CountedLarge {
        public static final boolean HAS_KEY = false;
        public static byte[] processSampleFromCdr(byte[] p, boolean keyOnly) { return BenchFilter_LargeTypeSupport.processSampleFromCdr(p, keyOnly); }
        public static Object getFieldFromCdr(byte[] p, String f) { generatedCalls++; return BenchFilter_LargeTypeSupport.getFieldFromCdr(p, f); }
        public static Object[] getFieldsFromCdr(byte[] p, String[] n) { generatedCalls++; return BenchFilter_LargeTypeSupport.getFieldsFromCdr(p, n); }
    }

    static void register(Dcps.DDS.DomainParticipant dp, String name, Class<?> support, byte[] ti, byte[] to, int access) {
        check(ZzddsRuntime.registerTypeSupport(dp, name, support) == 0, "register " + name);
        check(ZzddsRuntime.registerTypeMetadata(dp, name, ti, to) == 0, "register metadata of " + name);
        check(ZzddsRuntime.setTypeFieldAccess(dp, name, access) == 0, "set field access of " + name);
    }

    static long cdrFilter(Dcps.DDS.DomainParticipant dp, String name, String topic) {
        Dcps.DDS.Topic t = dp.create_topic(topic, name, null, null, 0);
        check(t != null, "create topic " + topic);
        Dcps.DDS.ContentFilteredTopic cft = dp.create_contentfilteredtopic(topic + "Cft", t, EXPRESSION, Collections.emptyList());
        check(cft != null, "create ContentFilteredTopic " + topic + "Cft");
        long f = ZzddsRuntime.cdrFilterCreate(cft);
        check(f != 0, "create the filter of " + topic);
        return f;
    }

    /** A direct buffer holding the XCDR2 sample `serialize` writes after the
     * appendable encapsulation header. */
    interface Body { void write(ByteBuffer b); }
    static ByteBuffer encode(Body body) {
        ByteBuffer heap = ByteBuffer.allocate(LARGE_SKIP + 256).order(ByteOrder.LITTLE_ENDIAN);
        heap.put((byte) 0x00).put((byte) 0x09).put((byte) 0x00).put((byte) 0x00);
        body.write(heap);
        heap.flip();
        ByteBuffer direct = ByteBuffer.allocateDirect(heap.remaining());
        direct.put(heap).flip();
        return direct;
    }

    /** Median nanoseconds per match of `rounds` rounds of `iters`, after one
     * untimed round. */
    static double timeFilter(long f, ByteBuffer p, boolean expect, int rounds, int iters) {
        int len = p.remaining();
        for (int i = 0; i < iters; i++) ZzddsRuntime.cdrFilterMatch(f, p, len);
        double[] per = new double[rounds];
        for (int r = 0; r < rounds; r++) {
            int passed = 0;
            long t0 = System.nanoTime();
            for (int i = 0; i < iters; i++) if (ZzddsRuntime.cdrFilterMatch(f, p, len)) passed++;
            per[r] = (double) (System.nanoTime() - t0) / iters;
            check(passed == (expect ? iters : 0), "the filter's result");
        }
        Arrays.sort(per);
        return per[rounds / 2];
    }

    public static void main(String[] args) {
        boolean quick = Arrays.asList(args).contains("--quick");
        int rounds = quick ? 3 : 15;
        int iters = quick ? 20 : 20000;
        String base = System.getenv("ZZDDS_TEST_DOMAIN_BASE");
        int domain = base != null ? Integer.parseInt(base) : 99;

        Dcps.DDS.DomainParticipantFactory factory = io.zzdds.ext.Zzdds.zzdds.DomainParticipantFactory.create();
        check(factory != null, "create factory");
        Dcps.DDS.DomainParticipant dp = factory.create_participant(domain, null, null, 0);
        check(dp != null, "create participant");

        List<Byte> blob = new ArrayList<>(Collections.nCopies(LARGE_SKIP, (byte) 0x5a));
        ByteBuffer[] payloads = new ByteBuffer[4];
        for (int c = 0; c < 4; c++) {
            final int a = c % 2 == 0 ? 1 : 2;
            if (c < 2) {
                Bench_filter.BenchFilter.Small v = new Bench_filter.BenchFilter.Small();
                v.set_a(a);
                v.set_filler(2);
                v.set_target(7);
                payloads[c] = encode(b -> v.serialize(b, 4, 2));
            } else {
                Bench_filter.BenchFilter.Large v = new Bench_filter.BenchFilter.Large();
                v.set_a(a);
                v.set_filler(blob);
                v.set_target(7);
                payloads[c] = encode(b -> v.serialize(b, 4, 2));
            }
        }
        String[] labels = { "small skip, match", "small skip, early reject", "large skip, match", "large skip, early reject" };
        Class<?>[] supports = { BenchFilter_SmallTypeSupport.class, BenchFilter_LargeTypeSupport.class };
        Class<?>[] counted = { CountedSmall.class, CountedLarge.class };
        byte[][] ti = { Bench_filter.BenchFilter.Small.typeInformation(), Bench_filter.BenchFilter.Large.typeInformation() };
        byte[][] to = { Bench_filter.BenchFilter.Small.typeObjects(), Bench_filter.BenchFilter.Large.typeObjects() };
        int[] access = { ZzddsRuntime.FIELD_ACCESS_GENERATED, ZzddsRuntime.FIELD_ACCESS_DYNAMIC };

        // Timed registrations, one of each type for each access; and counted
        // ones, whose extra call stays out of the timings. These are left at
        // auto, which for types registered from Java is the TypeObjects.
        long[][] filters = new long[2][2];
        long[] checked = new long[2];
        for (int t = 0; t < 2; t++) {
            for (int a = 0; a < 2; a++) {
                String name = "BenchFilter::" + (t == 0 ? "Small/" : "Large/") + a;
                register(dp, name, supports[t], ti[t], to[t], access[a]);
                filters[t][a] = cdrFilter(dp, name, "BenchFilter" + t + a);
            }
            String name = "BenchFilter::" + (t == 0 ? "Small" : "Large") + "/counted";
            register(dp, name, counted[t], ti[t], to[t], ZzddsRuntime.FIELD_ACCESS_AUTO);
            checked[t] = cdrFilter(dp, name, "BenchFilter" + t + "Counted");
        }

        int viewWins = 0;
        for (int c = 0; c < 4; c++) {
            int t = c / 2;
            boolean expect = c % 2 == 0;
            double[] ns = new double[2];
            for (int a = 0; a < 2; a++) ns[a] = timeFilter(filters[t][a], payloads[c], expect, rounds, iters);
            generatedCalls = 0;
            check(ZzddsRuntime.cdrFilterMatch(checked[t], payloads[c], payloads[c].remaining()) == expect, "the counted filter's result");
            check(generatedCalls == 0, "the TypeObject path called a generated getter (" + labels[c] + ")");
            if (ns[1] < ns[0]) viewWins++;
            System.out.printf("bench-filter java: %-26s generated %8.1f ns  dynamic %8.1f ns%n", labels[c], ns[0], ns[1]);
        }
        System.out.printf("bench-filter java: the view is faster in %d of 4 cases: auto %s%s%n", viewWins,
                viewWins == 4 ? "reads through the view" : "keeps the generated getter",
                quick ? " (quick run: timings not meaningful)" : "");

        // The wrappers' edges.
        check(ZzddsRuntime.setTypeFieldAccess(dp, "Unregistered", ZzddsRuntime.FIELD_ACCESS_AUTO) == Dcps.DDS.RETCODE_BAD_PARAMETER.value,
                "the access of an unregistered type");
        check(ZzddsRuntime.setTypeFieldAccess(dp, "BenchFilter::Small/0", ZzddsRuntime.FIELD_ACCESS_DYNAMIC) == Dcps.DDS.RETCODE_PRECONDITION_NOT_MET.value,
                "the access of a type in use");
        check(ZzddsRuntime.cdrFilterMatch(0, payloads[1], payloads[1].remaining()), "a null filter passes");
        boolean refused = false;
        try {
            ZzddsRuntime.cdrFilterMatch(filters[0][0], ByteBuffer.allocate(8), 8);
        } catch (IllegalArgumentException e) {
            refused = true;
        }
        check(refused, "a heap buffer is refused");
        refused = false;
        try {
            ZzddsRuntime.cdrFilterMatch(filters[0][0], payloads[0], payloads[0].capacity() + 1);
        } catch (IllegalArgumentException e) {
            refused = true;
        }
        check(refused, "a length past the buffer is refused");
        Dcps.DDS.Topic edgeTopic = dp.create_topic("BenchFilterEdges", "BenchFilter::Small/0", null, null, 0);
        Dcps.DDS.ContentFilteredTopic edgeCft = dp.create_contentfilteredtopic("BenchFilterEdgesCft", edgeTopic, EXPRESSION, Collections.emptyList());
        check(dp.delete_contentfilteredtopic(edgeCft) == 0, "delete a ContentFilteredTopic");
        check(ZzddsRuntime.cdrFilterCreate(edgeCft) == 0, "a deleted ContentFilteredTopic has no filter");

        for (long[] row : filters) for (long f : row) ZzddsRuntime.cdrFilterDelete(f);
        for (long f : checked) ZzddsRuntime.cdrFilterDelete(f);
        check(dp.delete_contained_entities() == 0, "delete_contained_entities");
        check(factory.delete_participant(dp) == 0, "delete_participant");
    }
}
