// Java binding: the built-in types of DDS-XTypes 1.3 §7.6.5 and Annex E.
//
// Every participant has them registered; zzdds.jar's io.zzdds.builtin
// wrappers write and read them, with Annex E's writer operations on top of
// the generated ones. Compiled against zzdds.jar and run by
// `zig build -Djava-binding=true test-bindings`.

import io.zzdds.builtin.Builtin_types;
import io.zzdds.builtin.DDS_BytesDataReader;
import io.zzdds.builtin.DDS_BytesDataWriter;
import io.zzdds.builtin.DDS_KeyedBytesDataReader;
import io.zzdds.builtin.DDS_KeyedBytesDataWriter;
import io.zzdds.builtin.DDS_KeyedStringDataReader;
import io.zzdds.builtin.DDS_KeyedStringDataWriter;
import io.zzdds.builtin.DDS_StringDataReader;
import io.zzdds.builtin.DDS_StringDataWriter;
import io.zzdds.dcps.Dcps;

import java.util.Arrays;
import java.util.List;
import java.util.function.Supplier;

public class JavaBuiltinTypes {
    static final int OK = Dcps.DDS.RETCODE_OK.value;
    static final int BAD_PARAMETER = Dcps.DDS.RETCODE_BAD_PARAMETER.value;

    static void check(boolean cond, String msg) {
        if (!cond) throw new AssertionError("FAIL: " + msg);
    }

    /** The next sample {@code take} returns within ten seconds. */
    static <S> S takeWithin(Supplier<S> take) throws InterruptedException {
        long deadline = System.nanoTime() + 10_000_000_000L;
        while (System.nanoTime() < deadline) {
            S s = take.get();
            if (s != null) return s;
            Thread.sleep(20);
        }
        throw new AssertionError("FAIL: no sample within ten seconds");
    }

    static void awaitMatch(Dcps.DDS.DataWriter writer) throws InterruptedException {
        Dcps.DDS.PublicationMatchedStatus status = new Dcps.DDS.PublicationMatchedStatus();
        long deadline = System.nanoTime() + 10_000_000_000L;
        while (System.nanoTime() < deadline) {
            check(writer.get_publication_matched_status(status) == OK, "get_publication_matched_status");
            if (status.get_current_count() > 0) return;
            Thread.sleep(20);
        }
        throw new AssertionError("FAIL: writer never matched");
    }

    static List<Byte> list(int... bytes) {
        Byte[] out = new Byte[bytes.length];
        for (int i = 0; i < bytes.length; i++) out[i] = (byte) bytes[i];
        return Arrays.asList(out);
    }

    static Dcps.DDS.DomainParticipant dpW, dpR;
    static Dcps.DDS.Publisher pub;
    static Dcps.DDS.Subscriber sub;
    static Dcps.DDS.DataWriterQos wq;
    static Dcps.DDS.DataReaderQos rq;

    /** A matched writer and reader of a built-in type, which needs no registration. */
    static Object[] pair(String topic, String typeName) throws InterruptedException {
        Dcps.DDS.Topic tw = dpW.create_topic(topic, typeName, null, null, 0);
        Dcps.DDS.Topic tr = dpR.create_topic(topic, typeName, null, null, 0);
        check(tw != null && tr != null, "created " + typeName + " topics without registering");
        Dcps.DDS.DataReader r = sub.create_datareader(tr, rq, null, 0);
        Dcps.DDS.DataWriter w = pub.create_datawriter(tw, wq, null, 0);
        check(r != null && w != null, "created " + typeName + " endpoints");
        awaitMatch(w);
        return new Object[] { w, r };
    }

    public static void main(String[] args) throws Exception {
        System.out.println("Java built-in types:");
        String base = System.getenv("ZZDDS_TEST_DOMAIN_BASE");
        int domain = (base != null ? Integer.parseInt(base) : 44) + 3;
        Dcps.DDS.DomainParticipantFactory factory = Dcps.DDS.DomainParticipantFactory.get_instance();
        dpW = factory.create_participant(domain, null, null, 0);
        dpR = factory.create_participant(domain, null, null, 0);
        check(dpW != null && dpR != null, "created participants");
        pub = dpW.create_publisher(null, null, 0);
        sub = dpR.create_subscriber(null, null, 0);
        check(pub != null && sub != null, "created publisher and subscriber");
        wq = new Dcps.DDS.DataWriterQos();
        check(pub.get_default_datawriter_qos(wq) == OK, "default writer QoS");
        wq.get_reliability().set_kind(Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);
        wq.get_history().set_kind(Dcps.DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS);
        rq = new Dcps.DDS.DataReaderQos();
        check(sub.get_default_datareader_qos(rq) == OK, "default reader QoS");
        rq.get_reliability().set_kind(Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);
        rq.get_history().set_kind(Dcps.DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS);

        // DDS::String: the generated write, as Annex E adds nothing for it.
        {
            Object[] p = pair("JavaBuiltinString", "DDS::String");
            DDS_StringDataWriter w = new DDS_StringDataWriter((Dcps.DDS.DataWriter) p[0]);
            DDS_StringDataReader r = new DDS_StringDataReader((Dcps.DDS.DataReader) p[1]);
            Builtin_types.DDS.String v = new Builtin_types.DDS.String();
            v.set_value("hello");
            check(w.write(v, 0L) == OK, "String write");
            DDS_StringDataReader.Sample s = takeWithin(r::take);
            check(s.validData && s.data.get_value().equals("hello"), "String round trip");
            System.out.println("  DDS::String: OK");
        }

        // DDS::KeyedString and the keyed operations.
        {
            Object[] p = pair("JavaBuiltinKeyedString", "DDS::KeyedString");
            DDS_KeyedStringDataWriter w = new DDS_KeyedStringDataWriter((Dcps.DDS.DataWriter) p[0]);
            DDS_KeyedStringDataReader r = new DDS_KeyedStringDataReader((Dcps.DDS.DataReader) p[1]);
            long h = w.register_instance_w_key("k1");
            check(h != 0, "register_instance_w_key");
            check(w.register_instance_w_key_w_timestamp("k1", 5, 0) == h, "register_instance_w_key_w_timestamp");
            check(w.lookup_instance_w_key("k1") == h, "lookup_instance_w_key");
            check(w.lookup_instance_w_key("absent") == 0, "lookup_instance_w_key of an unknown key");
            check(w.register_instance_w_key(null) == 0 && w.lookup_instance_w_key(null) == 0, "null keys are HANDLE_NIL");
            String[] key = { "replaced" };
            check(w.get_key_value_w_key(key, h) == OK && key[0].equals("k1"), "get_key_value_w_key");
            String[] kept = { "kept" };
            check(w.get_key_value_w_key(kept, 0L) != OK && kept[0].equals("kept"), "get_key_value_w_key of HANDLE_NIL");
            check(w.get_key_value_w_key(new String[0], h) == BAD_PARAMETER, "get_key_value_w_key without a slot");

            check(w.write_string_w_key("k1", "v1", h) == OK, "write_string_w_key");
            DDS_KeyedStringDataReader.Sample s = takeWithin(r::take);
            check(s.validData && s.data.get_key().equals("k1") && s.data.get_value().equals("v1"), "write_string_w_key sample");
            check(w.write_string_w_key_w_timestamp("k1", "v2", 0L, 7, 9) == OK, "write_string_w_key_w_timestamp");
            s = takeWithin(r::take);
            check(s.data.get_value().equals("v2") && s.info.get_source_timestamp().get_sec() == 7
                    && s.info.get_source_timestamp().get_nanosec() == 9, "timestamped sample");
            check(w.write_string_w_key(null, "v", 0L) == BAD_PARAMETER && w.write_string_w_key("k", null, 0L) == BAD_PARAMETER,
                    "write_string_w_key of null is BAD_PARAMETER");

            check(w.dispose_w_key("k1") == OK, "dispose_w_key");
            s = takeWithin(r::take);
            check(!s.validData && s.instanceState == Dcps.DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE.value, "dispose_w_key disposes");
            check(w.write_string_w_key("k2", "v", 0L) == OK, "write k2");
            takeWithin(r::take);
            check(w.dispose_w_key_w_timestamp("k2", 8, 0) == OK, "dispose_w_key_w_timestamp");
            s = takeWithin(r::take);
            check(!s.validData && s.info.get_source_timestamp().get_sec() == 8, "disposed at its time");
            check(w.write_string_w_key("k3", "v", 0L) == OK, "write k3");
            takeWithin(r::take);
            check(w.unregister_instance_w_key("k3") == OK, "unregister_instance_w_key");
            check(!takeWithin(r::take).validData, "unregister_instance_w_key ends the instance");
            check(w.write_string_w_key("k4", "v", 0L) == OK, "write k4");
            takeWithin(r::take);
            check(w.unregister_instance_w_key_w_timestamp("k4", 9, 0) == OK, "unregister_instance_w_key_w_timestamp");
            s = takeWithin(r::take);
            check(!s.validData && s.info.get_source_timestamp().get_sec() == 9, "unregistered at its time");
            check(w.dispose_w_key(null) == BAD_PARAMETER && w.unregister_instance_w_key(null) == BAD_PARAMETER,
                    "null keys are BAD_PARAMETER");
            System.out.println("  DDS::KeyedString: OK");
        }

        byte[] data = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
        // DDS::Bytes: write_w_bytes takes a window of the buffer.
        {
            Object[] p = pair("JavaBuiltinBytes", "DDS::Bytes");
            DDS_BytesDataWriter w = new DDS_BytesDataWriter((Dcps.DDS.DataWriter) p[0]);
            DDS_BytesDataReader r = new DDS_BytesDataReader((Dcps.DDS.DataReader) p[1]);
            check(w.write_w_bytes(data, 2, 3, 0L) == OK, "write_w_bytes");
            check(takeWithin(r::take).data.get_value().equals(list(2, 3, 4)), "write_w_bytes window");
            check(w.write_w_bytes_w_timestamp(data, 8, 2, 0L, 11, 0) == OK, "write_w_bytes_w_timestamp");
            DDS_BytesDataReader.Sample s = takeWithin(r::take);
            check(s.data.get_value().equals(list(8, 9)) && s.info.get_source_timestamp().get_sec() == 11, "timestamped window");
            check(w.write_w_bytes(null, 0, 0, 0L) == OK, "empty window of null");
            check(takeWithin(r::take).data.get_value().isEmpty(), "empty window round trip");
            int[][] bad = { { -1, 1 }, { 0, -1 }, { 9, 2 }, { 11, 0 }, { Integer.MAX_VALUE, Integer.MAX_VALUE } };
            for (int[] b : bad) {
                check(w.write_w_bytes(data, b[0], b[1], 0L) == BAD_PARAMETER, "write_w_bytes(" + b[0] + ", " + b[1] + ")");
            }
            check(w.write_w_bytes(null, 0, 1, 0L) == BAD_PARAMETER, "write_w_bytes of null");
            System.out.println("  DDS::Bytes: OK");
        }

        // DDS::KeyedBytes.
        {
            Object[] p = pair("JavaBuiltinKeyedBytes", "DDS::KeyedBytes");
            DDS_KeyedBytesDataWriter w = new DDS_KeyedBytesDataWriter((Dcps.DDS.DataWriter) p[0]);
            DDS_KeyedBytesDataReader r = new DDS_KeyedBytesDataReader((Dcps.DDS.DataReader) p[1]);
            check(w.write_bytes_w_key("b1", data, 4, 4, 0L) == OK, "write_bytes_w_key");
            DDS_KeyedBytesDataReader.Sample s = takeWithin(r::take);
            check(s.data.get_key().equals("b1") && s.data.get_value().equals(list(4, 5, 6, 7)), "write_bytes_w_key sample");
            check(w.write_bytes_w_key_w_timestamp("b1", data, 0, 1, 0L, 12, 0) == OK, "write_bytes_w_key_w_timestamp");
            s = takeWithin(r::take);
            check(s.data.get_value().equals(list(0)) && s.info.get_source_timestamp().get_sec() == 12, "timestamped keyed window");
            check(w.write_bytes_w_key("b1", data, 5, 6, 0L) == BAD_PARAMETER, "write_bytes_w_key past the end");
            check(w.write_bytes_w_key(null, data, 0, 1, 0L) == BAD_PARAMETER, "write_bytes_w_key of a null key");
            check(w.lookup_instance_w_key("b1") != 0, "KeyedBytes lookup_instance_w_key");
            System.out.println("  DDS::KeyedBytes: OK");
        }

        check(dpR.delete_contained_entities() == OK, "dpR.delete_contained_entities");
        check(dpW.delete_contained_entities() == OK, "dpW.delete_contained_entities");
        check(factory.delete_participant(dpR) == OK, "delete_participant(dpR)");
        check(factory.delete_participant(dpW) == OK, "delete_participant(dpW)");
        System.out.println("Java built-in types: PASS");
    }
}
