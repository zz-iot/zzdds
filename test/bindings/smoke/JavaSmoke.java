// Java binding smoke test — unlike c_smoke.c/cpp_smoke.cpp/zig_smoke.zig
// (which only round-trip CDR against a NULL writer/reader), this one is a
// genuine end-to-end run: two real DomainParticipants, real UDP-based
// SPDP/SEDP discovery, a DataReaderListener registered from Java whose
// callbacks fire on zzdds's own background network thread, and a real
// sample written and read back. The Java JNI bridge's failure modes (entity
// box/unbox, QoS/status struct marshaling, listener upcalls) only show up
// under real execution, not by inspecting generated source — see zidl's
// Java backend history for the bugs this exact shape of test caught.
//
// Compiled and run by `zig build -Djava-binding=true test-bindings`.

import io.zzdds.dcps.Dcps;
import io.zzdds.ext.Zzdds;

import java.lang.ref.WeakReference;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

public class JavaSmoke {
    static void check(boolean cond, String msg) {
        if (!cond) throw new AssertionError("FAIL: " + msg);
    }

    // Delegate to the generated support while observing native filter dispatch.
    public static final class StatusSupport {
        static int batches, scalars;
        static String[] names;
        static int failure;

        public static final boolean HAS_KEY = BindingSmokeStatusTypeSupport.HAS_KEY;
        static int processed;

        public static byte[] processSampleFromCdr(byte[] data, boolean keyOnly) {
            ++processed;
            return BindingSmokeStatusTypeSupport.processSampleFromCdr(data, keyOnly);
        }
        public static byte[] projectKeyFromCdr(byte[] data) {
            return BindingSmokeStatusTypeSupport.projectKeyFromCdr(data);
        }
        public static Object getFieldFromCdr(byte[] data, String field) {
            ++scalars;
            return BindingSmokeStatusTypeSupport.getFieldFromCdr(data, field);
        }
        public static Object[] getFieldsFromCdr(byte[] data, String[] fields) {
            ++batches;
            names = fields;
            if (failure == 1) throw new IllegalArgumentException("projection failed");
            if (failure == 2) return new Object[0];
            return BindingSmokeStatusTypeSupport.getFieldsFromCdr(data, fields);
        }
    }

    static Dcps.DDS.QueryCondition query(Dcps.DDS.DataReader reader, String expr) {
        Dcps.DDS.QueryCondition q = reader.create_querycondition(
            Dcps.DDS.ANY_SAMPLE_STATE.value, Dcps.DDS.ANY_VIEW_STATE.value,
            Dcps.DDS.ANY_INSTANCE_STATE.value, expr, java.util.Collections.emptyList());
        check(q != null, "create_querycondition " + expr);
        return q;
    }

    static void checkFilterBatch(Dcps.DDS.DataReader reader, Binding_smoke.BindingSmokeStatus sample) {
        for (int version : new int[] {1, 2}) {
            java.nio.ByteBuffer buf = java.nio.ByteBuffer.allocate(256).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            buf.putInt(version == 1 ? 0x0100 : 0x0900);
            sample.serialize(buf, 4, version);
            byte[] data = java.util.Arrays.copyOf(buf.array(), buf.position());
            String[] names = {"label", "unknown", "id", "count"};
            Object[] values = BindingSmokeStatusTypeSupport.getFieldsFromCdr(data, names);
            check(java.util.Arrays.equals(values, new Object[] {"java-smoke", null, 7L, 42L}),
                  "ordered mixed fields in XCDR" + version);
        }

        Dcps.DDS.QueryCondition yes = query(reader, "id = 7 AND label = 'java-smoke' AND id < count");
        Dcps.DDS.QueryCondition no = query(reader, "id = 7 AND label = 'other'");
        StatusSupport.batches = StatusSupport.scalars = 0;
        check(yes.get_trigger_value(), "multi-field query matches");
        check(StatusSupport.batches == 1 && StatusSupport.scalars == 0 &&
              java.util.Arrays.equals(StatusSupport.names, new String[] {"id", "label", "count"}),
              "one projection of distinct fields in expression order");
        check(!no.get_trigger_value(), "query compares the string");
        Dcps.DDS.QueryCondition repeated = query(reader, "id = 7 AND id < 10");
        Dcps.DDS.QueryCondition skipped = query(reader, "id = 7 OR unknown = 1");
        check(repeated.get_trigger_value() && java.util.Arrays.equals(StatusSupport.names, new String[] {"id"}),
              "a repeated field uses a one-element batch");
        check(skipped.get_trigger_value() && StatusSupport.scalars == 0,
              "an unavailable field in a skipped branch does not force scalar retry");
        check(reader.delete_readcondition(repeated) == 0 && reader.delete_readcondition(skipped) == 0,
              "delete repeated and short-circuit queries");
        for (int failure : new int[] {1, 2}) {
            StatusSupport.failure = failure;
            StatusSupport.scalars = 0;
            check(yes.get_trigger_value() && StatusSupport.scalars > 0, "failed batch retries individual fields");
        }
        StatusSupport.failure = 0;
        check(reader.delete_readcondition(yes) == 0 && reader.delete_readcondition(no) == 0, "delete queries");
        System.out.println("  batch filter projection and scalar retry: OK");
    }

    // On the shared runtime one listener identity runs one invocation at a
    // time wherever it is installed. A Java listener object set on two
    // readers must be one identity: while its callback for one reader is
    // blocked, its callback for the other must wait, not run alongside. With
    // a native context per registration (one identity each), it would.
    static void checkOneIdentity(Zzdds.zzdds.Subscriber zdSubscriber, Dcps.DDS.Topic topic,
                                 Dcps.DDS.DataReaderQos qos, BindingSmokeStatusDataWriter writer,
                                 Binding_smoke.BindingSmokeStatus sample) throws Exception {
        final CountDownLatch ready = new CountDownLatch(2);
        final CountDownLatch firstEntered = new CountDownLatch(1);
        final CountDownLatch release = new CountDownLatch(1);
        final CountDownLatch secondEntered = new CountDownLatch(1);
        final AtomicBoolean first = new AtomicBoolean(true);
        final AtomicInteger active = new AtomicInteger();
        final AtomicBoolean overlapped = new AtomicBoolean(false);

        Zzdds.zzdds.DataReaderListenerEx shared = new Zzdds.zzdds.DataReaderListenerEx() {
            public void on_requested_deadline_missed(Dcps.DDS.DataReader r, Dcps.DDS.RequestedDeadlineMissedStatus s) {}
            public void on_requested_incompatible_qos(Dcps.DDS.DataReader r, Dcps.DDS.RequestedIncompatibleQosStatus s) {}
            public void on_sample_rejected(Dcps.DDS.DataReader r, Dcps.DDS.SampleRejectedStatus s) {}
            public void on_liveliness_changed(Dcps.DDS.DataReader r, Dcps.DDS.LivelinessChangedStatus s) {}
            public void on_data_available(Dcps.DDS.DataReader r) {
                if (active.incrementAndGet() > 1) overlapped.set(true);
                try {
                    if (first.getAndSet(false)) {
                        firstEntered.countDown();
                        release.await(10, TimeUnit.SECONDS);
                    } else {
                        secondEntered.countDown();
                    }
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                } finally {
                    active.decrementAndGet();
                }
            }
            public void on_subscription_matched(Dcps.DDS.DataReader r, Dcps.DDS.SubscriptionMatchedStatus s) {}
            public void on_sample_lost(Dcps.DDS.DataReader r, Dcps.DDS.SampleLostStatus s) {}
            public void on_reliable_writer_ready(int writerHandle, boolean isReady) {
                if (isReady) ready.countDown();
            }
            public void on_writer_match_changed(int writerHandle, boolean matched) {}
        };
        Dcps.DDS.DataReader a = zdSubscriber.create_datareader_ex(topic, qos, shared, 0xFFFFFFFF);
        Dcps.DDS.DataReader b = zdSubscriber.create_datareader_ex(topic, qos, shared, 0xFFFFFFFF);
        check(a != null && b != null, "create_datareader_ex() of two readers sharing a listener returned non-null");
        check(ready.await(20, TimeUnit.SECONDS), "both readers sharing a listener became reliable-ready within 20s");

        check(writer.write(sample, 0L) == 0, "writer.write() to the readers sharing a listener rc == 0");
        check(firstEntered.await(10, TimeUnit.SECONDS), "the shared listener's first on_data_available fired within 10s");
        // The other reader's callback is due now; it must not start while
        // the first is blocked.
        check(!secondEntered.await(1, TimeUnit.SECONDS), "the shared listener ran for the second reader while blocked for the first");
        release.countDown();
        check(secondEntered.await(10, TimeUnit.SECONDS), "the shared listener ran for the second reader once the first returned");
        check(!overlapped.get(), "the shared listener's callbacks never overlapped");

        Dcps.DDS.Subscriber subscriber = a.get_subscriber();
        check(subscriber.delete_datareader(a) == 0, "delete_datareader(a) rc == 0");
        check(subscriber.delete_datareader(b) == 0, "delete_datareader(b) rc == 0");
    }

    // A call that registers a listener and fails leaves the registration with
    // the caller, so the binding must drop the reference it took on the
    // listener. set_listener and set_listener_ex on a writer whose deletion has
    // begun return ALREADY_DELETED from the core. On the shared runtime,
    // deleting a writer waits for its running callback before retiring the
    // wrapper, so a call from that callback still reaches the core. The
    // callback retries until the core rejects; each rejected listener must
    // then be collectable. (A writer, since Java reaches set_listener_ex only
    // through ZzddsRuntime.asZzddsDataWriter; the C++ test covers a reader.)
    static class Probe implements Dcps.DDS.DataWriterListener {
        public void on_offered_deadline_missed(Dcps.DDS.DataWriter w, Dcps.DDS.OfferedDeadlineMissedStatus s) {}
        public void on_offered_incompatible_qos(Dcps.DDS.DataWriter w, Dcps.DDS.OfferedIncompatibleQosStatus s) {}
        public void on_liveliness_lost(Dcps.DDS.DataWriter w, Dcps.DDS.LivelinessLostStatus s) {}
        public void on_publication_matched(Dcps.DDS.DataWriter w, Dcps.DDS.PublicationMatchedStatus s) {}
    }

    static class ProbeEx extends Probe implements Zzdds.zzdds.DataWriterListenerEx {
        public void on_reliable_reader_ready(int readerHandle, boolean isReady) {}
        public void on_reader_match_changed(int readerHandle, boolean matched) {}
    }

    static final class Rejection {
        final CountDownLatch entered = new CountDownLatch(1);
        final CountDownLatch deleting = new CountDownLatch(1);
        final CountDownLatch done = new CountDownLatch(1);
        final AtomicBoolean first = new AtomicBoolean(true);
        volatile Zzdds.zzdds.DataWriter writer;
        volatile int plainRc = -1;
        volatile int exRc = -1;
        final WeakReference<?>[] plainRejected = new WeakReference<?>[1];
        final WeakReference<?>[] exRejected = new WeakReference<?>[1];
    }

    // The probe is reachable only through `rejected` and the binding once this returns.
    static int setProbe(Zzdds.zzdds.DataWriter w, boolean ex, WeakReference<?>[] rejected) {
        int mask = Dcps.DDS.PUBLICATION_MATCHED_STATUS.value;
        if (ex) {
            ProbeEx p = new ProbeEx();
            rejected[0] = new WeakReference<>(p);
            return w.set_listener_ex(p, mask);
        }
        Probe p = new Probe();
        rejected[0] = new WeakReference<>(p);
        return w.set_listener(p, mask);
    }

    static int setUntilRejected(Zzdds.zzdds.DataWriter w, boolean ex, WeakReference<?>[] rejected) throws InterruptedException {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(20);
        while (System.nanoTime() < deadline) {
            int rc = setProbe(w, ex, rejected);
            if (rc != 0) return rc;
            Thread.sleep(1);
        }
        return -1;
    }

    static boolean collected(WeakReference<?> ref) throws InterruptedException {
        for (int i = 0; i < 100 && ref.get() != null; i++) {
            System.gc();
            Thread.sleep(50);
        }
        return ref.get() == null;
    }

    // A reader listener that throws, reached through notify_datareaders from
    // its subscriber's on_data_on_readers: the bridge reports the failure and
    // notify_datareaders returns ERROR, with nothing thrown past the bridge.
    // TRANSIENT_LOCAL, so the sample written before the reader exists reaches
    // it once matched.
    static void checkFailingChildListener(Dcps.DDS.DomainParticipant dpWriter, Dcps.DDS.Publisher publisher,
                                          Dcps.DDS.DomainParticipant dpReader) throws Exception {
        Dcps.DDS.Topic wTopic = dpWriter.create_topic("JavaSmokeFailingChild", "BindingSmokeStatus", null, null, 0);
        Dcps.DDS.Topic rTopic = dpReader.create_topic("JavaSmokeFailingChild", "BindingSmokeStatus", null, null, 0);
        check(wTopic != null && rTopic != null, "failing-child topics created");
        Dcps.DDS.DataWriterQos wQos = new Dcps.DDS.DataWriterQos();
        publisher.get_default_datawriter_qos(wQos);
        wQos.get_reliability().set_kind(Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);
        wQos.get_durability().set_kind(Dcps.DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS);
        Dcps.DDS.DataWriter rawWriter = publisher.create_datawriter(wTopic, wQos, null, 0);
        check(rawWriter != null, "failing-child writer created");
        Binding_smoke.BindingSmokeStatus sample = new Binding_smoke.BindingSmokeStatus();
        sample.set_id(11);
        sample.set_label("failing-child");
        check(new BindingSmokeStatusDataWriter(rawWriter).write(sample, 0L) == 0, "failing-child write rc == 0");

        final AtomicInteger notifyRc = new AtomicInteger(-1);
        final AtomicInteger thrown = new AtomicInteger();
        final CountDownLatch notified = new CountDownLatch(1);
        Dcps.DDS.SubscriberListener subListener = new Dcps.DDS.SubscriberListener() {
            public void on_requested_deadline_missed(Dcps.DDS.DataReader r, Dcps.DDS.RequestedDeadlineMissedStatus s) {}
            public void on_requested_incompatible_qos(Dcps.DDS.DataReader r, Dcps.DDS.RequestedIncompatibleQosStatus s) {}
            public void on_sample_rejected(Dcps.DDS.DataReader r, Dcps.DDS.SampleRejectedStatus s) {}
            public void on_liveliness_changed(Dcps.DDS.DataReader r, Dcps.DDS.LivelinessChangedStatus s) {}
            public void on_data_available(Dcps.DDS.DataReader r) {}
            public void on_subscription_matched(Dcps.DDS.DataReader r, Dcps.DDS.SubscriptionMatchedStatus s) {}
            public void on_sample_lost(Dcps.DDS.DataReader r, Dcps.DDS.SampleLostStatus s) {}
            public void on_data_on_readers(Dcps.DDS.Subscriber sub) {
                if (notified.getCount() == 0) return;
                notifyRc.set(sub.notify_datareaders());
                notified.countDown();
            }
        };
        final int DATA_ON_READERS = 1 << 9, DATA_AVAILABLE = 1 << 10;
        Dcps.DDS.Subscriber sub = dpReader.create_subscriber(null, subListener, DATA_ON_READERS);
        check(sub != null, "failing-child subscriber created");
        Dcps.DDS.DataReaderListener throwing = new Dcps.DDS.DataReaderListener() {
            public void on_requested_deadline_missed(Dcps.DDS.DataReader r, Dcps.DDS.RequestedDeadlineMissedStatus s) {}
            public void on_requested_incompatible_qos(Dcps.DDS.DataReader r, Dcps.DDS.RequestedIncompatibleQosStatus s) {}
            public void on_sample_rejected(Dcps.DDS.DataReader r, Dcps.DDS.SampleRejectedStatus s) {}
            public void on_liveliness_changed(Dcps.DDS.DataReader r, Dcps.DDS.LivelinessChangedStatus s) {}
            public void on_data_available(Dcps.DDS.DataReader r) {
                thrown.incrementAndGet();
                throw new IllegalStateException("failing child listener");
            }
            public void on_subscription_matched(Dcps.DDS.DataReader r, Dcps.DDS.SubscriptionMatchedStatus s) {}
            public void on_sample_lost(Dcps.DDS.DataReader r, Dcps.DDS.SampleLostStatus s) {}
        };
        Dcps.DDS.DataReaderQos rQos = new Dcps.DDS.DataReaderQos();
        sub.get_default_datareader_qos(rQos);
        rQos.get_reliability().set_kind(Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);
        rQos.get_durability().set_kind(Dcps.DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS);
        Dcps.DDS.DataReader rawReader = sub.create_datareader(rTopic, rQos, throwing, DATA_AVAILABLE);
        check(rawReader != null, "failing-child reader created");

        check(notified.await(20, TimeUnit.SECONDS), "on_data_on_readers ran notify_datareaders within 20s");
        check(thrown.get() == 1, "the throwing reader listener ran once");
        check(notifyRc.get() == Dcps.DDS.RETCODE_ERROR.value,
              "notify_datareaders returns ERROR for a child listener that threw (rc " + notifyRc.get() + ")");

        check(sub.delete_contained_entities() == 0, "failing-child subscriber's delete_contained_entities rc == 0");
        check(dpReader.delete_subscriber(sub) == 0, "failing-child subscriber deleted");
        check(publisher.delete_datawriter(rawWriter) == 0, "failing-child writer deleted");
        check(dpWriter.delete_topic(wTopic) == 0 && dpReader.delete_topic(rTopic) == 0, "failing-child topics deleted");
    }

    static void checkRejectedRegistrations(Zzdds.zzdds.Publisher zdPublisher, Dcps.DDS.Topic topic,
                                           Dcps.DDS.DataWriterQos qos) throws Exception {
        final Rejection rej = new Rejection();
        ProbeEx gate = new ProbeEx() {
            @Override
            public void on_publication_matched(Dcps.DDS.DataWriter w, Dcps.DDS.PublicationMatchedStatus s) {
                if (s.get_current_count() == 0 || !rej.first.getAndSet(false)) return;
                rej.entered.countDown();
                try {
                    if (!rej.deleting.await(20, TimeUnit.SECONDS)) return;
                    rej.plainRc = setUntilRejected(rej.writer, false, rej.plainRejected);
                    rej.exRc = setUntilRejected(rej.writer, true, rej.exRejected);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                } finally {
                    rej.done.countDown();
                }
            }
        };
        Dcps.DDS.DataWriter raw = zdPublisher.create_datawriter_ex(topic, qos, gate, Dcps.DDS.PUBLICATION_MATCHED_STATUS.value);
        check(raw != null, "create_datawriter_ex() of the rejecting writer returned non-null");
        rej.writer = (Zzdds.zzdds.DataWriter) io.zzdds.runtime.ZzddsRuntime.asZzddsDataWriter(raw);
        check(rej.writer != null, "asZzddsDataWriter() of the rejecting writer returned non-null");
        gate = null;
        check(rej.entered.await(20, TimeUnit.SECONDS), "the rejecting writer matched within 20s");
        rej.deleting.countDown();
        // Returns once the callback has returned.
        check(raw.get_publisher().delete_datawriter(raw) == 0, "delete_datawriter() of the rejecting writer rc == 0");
        check(rej.done.await(10, TimeUnit.SECONDS), "the rejecting callback finished");
        int deleted = Dcps.DDS.RETCODE_ALREADY_DELETED.value;
        check(rej.plainRc == deleted, "set_listener() on a writer being deleted returns ALREADY_DELETED, got " + rej.plainRc);
        check(rej.exRc == deleted, "set_listener_ex() on a writer being deleted returns ALREADY_DELETED, got " + rej.exRc);
        check(collected(rej.plainRejected[0]), "a listener set_listener() rejected is released");
        check(collected(rej.exRejected[0]), "a listener set_listener_ex() rejected is released");
    }

    // WaitSet and GuardCondition come from their generated constructors, and
    // wait() hands back the same GuardCondition object that was attached.
    /** get_key_value. Its raw path returns a DDS return code and the key the
     * instance keeps, key-only CDR when the type has a key projection, which
     * the generated types register. The generated wrappers fill a key
     * holder's key fields from it, also for an instance only registered, and
     * leave the holder's other fields alone. */
    static void checkGetKeyValue(Dcps.DDS.DataWriter rawWriter, Dcps.DDS.DataReader rawReader,
                                 BindingSmokeStatusDataWriter writer, BindingSmokeStatusDataReader reader,
                                 Binding_smoke.BindingSmokeStatus sample, long readerHandle,
                                 Dcps.DDS.DomainParticipant dp, Dcps.DDS.Publisher publisher) {
        final int ok = Dcps.DDS.RETCODE_OK.value;
        final int badParameter = Dcps.DDS.RETCODE_BAD_PARAMETER.value;
        byte[][] out = new byte[1][];
        boolean[] keyOnly = new boolean[1];
        long writerHandle = io.zzdds.runtime.ZzddsRuntime.lookupInstanceWriterRaw(rawWriter, sample.computeKeyHash());
        check(writerHandle != 0, "lookupInstanceWriterRaw() found the written instance");
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueWriter(rawWriter, writerHandle, out, keyOnly) == ok, "getKeyValueWriter() rc == OK");
        check(out[0] != null && keyOnly[0], "the writer keeps the instance's key-only CDR");
        out[0] = null;
        keyOnly[0] = false;
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueReader(rawReader, readerHandle, out, keyOnly) == ok, "getKeyValueReader() rc == OK");
        check(out[0] != null && keyOnly[0], "the reader keeps the instance's key-only CDR");
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueWriter(rawWriter, 0L, out, null) == badParameter, "getKeyValueWriter() of HANDLE_NIL is BAD_PARAMETER");
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueReader(rawReader, 0L, out, null) == badParameter, "getKeyValueReader() of HANDLE_NIL is BAD_PARAMETER");

        // The generated wrappers: only the key fields change.
        Binding_smoke.BindingSmokeStatus holder = new Binding_smoke.BindingSmokeStatus();
        holder.set_count(99);
        holder.set_label("kept");
        check(writer.get_key_value(holder, writerHandle) == ok, "writer.get_key_value() rc == OK");
        check(holder.get_id() == sample.get_id(), "writer.get_key_value() filled the key");
        check(holder.get_count() == 99 && "kept".equals(holder.get_label()), "writer.get_key_value() left the other fields alone");
        holder.set_id(0);
        check(reader.get_key_value(holder, readerHandle) == ok, "reader.get_key_value() rc == OK");
        check(holder.get_id() == sample.get_id(), "reader.get_key_value() filled the key");
        check(writer.get_key_value(holder, 0L) == badParameter, "writer.get_key_value() of HANDLE_NIL is BAD_PARAMETER");
        check(writer.get_key_value(null, writerHandle) == badParameter, "writer.get_key_value() of a null holder is BAD_PARAMETER");
        // An instance only registered has its key too.
        Binding_smoke.BindingSmokeStatus other = new Binding_smoke.BindingSmokeStatus();
        other.set_id(31);
        long registered = writer.register_instance(other);
        check(registered != 0, "writer.register_instance() returned a handle");
        check(writer.get_key_value(holder, registered) == ok && holder.get_id() == 31, "get_key_value() of an instance only registered");

        // A large sample: its instance keeps only the key, so no reader is needed.
        check(BindingSmokeBlobTypeSupport.register(dp, null) == 0, "TypeSupport.register (blob)");
        // register also registered the type's metadata: other bytes now conflict.
        check(io.zzdds.runtime.ZzddsRuntime.registerTypeMetadata(dp, "BindingSmokeBlob", new byte[1], new byte[1])
                == Dcps.DDS.RETCODE_PRECONDITION_NOT_MET.value, "TypeSupport.register registers type metadata");
        Dcps.DDS.Topic blobTopic = dp.create_topic("JavaSmokeBlob", "BindingSmokeBlob", null, null, 0);
        Dcps.DDS.DataWriter blobRaw = publisher.create_datawriter(blobTopic, null, null, 0);
        check(blobTopic != null && blobRaw != null, "create_topic/create_datawriter (blob)");
        BindingSmokeBlobDataWriter blobWriter = new BindingSmokeBlobDataWriter(blobRaw);
        Binding_smoke.BindingSmokeBlob blob = new Binding_smoke.BindingSmokeBlob();
        blob.set_id(3);
        java.util.List<Byte> data = new java.util.ArrayList<>();
        for (int i = 0; i < 6000; i++) data.add((byte) i);
        blob.set_data(data);
        check(blobWriter.write(blob, 0L) == 0, "blob write() rc == 0");
        long blobHandle = io.zzdds.runtime.ZzddsRuntime.lookupInstanceWriterRaw(blobRaw, blob.computeKeyHash());
        out[0] = null;
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueWriter(blobRaw, blobHandle, out, keyOnly) == ok, "getKeyValueWriter() of a 6000-byte sample rc == OK");
        check(out[0] != null && keyOnly[0] && out[0].length < 64, "a 6000-byte sample's instance keeps only its key");
        Binding_smoke.BindingSmokeBlob blobKey = new Binding_smoke.BindingSmokeBlob();
        check(blobWriter.get_key_value(blobKey, blobHandle) == ok && blobKey.get_id() == 3, "blob get_key_value() filled the key");
        check(publisher.delete_datawriter(blobRaw) == 0, "delete_datawriter (blob)");
        check(dp.delete_topic(blobTopic) == 0, "delete_topic (blob)");

        // A key over 4096 bytes: the projection and the Java runtime each
        // ask again at the size needed.
        check(BindingSmokeBigKeyTypeSupport.register(dp, null) == 0, "TypeSupport.register (big key)");
        Dcps.DDS.Topic bigTopic = dp.create_topic("JavaSmokeBigKey", "BindingSmokeBigKey", null, null, 0);
        Dcps.DDS.DataWriter bigRaw = publisher.create_datawriter(bigTopic, null, null, 0);
        check(bigTopic != null && bigRaw != null, "create_topic/create_datawriter (big key)");
        BindingSmokeBigKeyDataWriter bigWriter = new BindingSmokeBigKeyDataWriter(bigRaw);
        Binding_smoke.BindingSmokeBigKey big = new Binding_smoke.BindingSmokeBigKey();
        StringBuilder name = new StringBuilder();
        for (int i = 0; i < 5000; i++) name.append((char) ('a' + i % 26));
        big.set_name(name.toString());
        big.set_value(7);
        check(bigWriter.write(big, 0L) == 0, "big key write() rc == 0");
        long bigHandle = io.zzdds.runtime.ZzddsRuntime.lookupInstanceWriterRaw(bigRaw, big.computeKeyHash());
        out[0] = null;
        keyOnly[0] = false;
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueWriter(bigRaw, bigHandle, out, keyOnly) == ok, "getKeyValueWriter() of a 5000-byte key rc == OK");
        check(out[0] != null && keyOnly[0] && out[0].length > 5000, "a 5000-byte key is kept key-only, whole");
        Binding_smoke.BindingSmokeBigKey bigKey = new Binding_smoke.BindingSmokeBigKey();
        check(bigWriter.get_key_value(bigKey, bigHandle) == ok, "big key get_key_value() rc == OK");
        check(name.toString().equals(bigKey.get_name()) && bigKey.get_value() == 0, "big key get_key_value() filled the key, and only the key");
        check(publisher.delete_datawriter(bigRaw) == 0, "delete_datawriter (big key)");
        check(dp.delete_topic(bigTopic) == 0, "delete_topic (big key)");

        // Registered once: a registration is immutable.
        check(BindingSmokeMutableTypeSupport.register(dp, null) == 0, "TypeSupport.register (mutable)");
        check(BindingSmokeMutableKeylessTypeSupport.register(dp, null) == 0, "TypeSupport.register (mutable keyless)");
        checkMutableTopics(dp, publisher, BindingSmokeMutableDataWriter.XCDR1, (byte) 0x03,
                new byte[] { 0x00, 0x03, 0x00, 0x00, 0x02, 0x7f, 0x00, 0x00 });
        checkMutableTopics(dp, publisher, BindingSmokeMutableDataWriter.XCDR2, (byte) 0x0b,
                new byte[] { 0x00, 0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 });
    }

    /** A ContentFilteredTopic on a nested member: generated getters don't
     *  reach it, so the reader's participant reads it through the type's
     *  TypeObjects. */
    static void checkNestedFilter(Dcps.DDS.DomainParticipant dpWriter, Dcps.DDS.DomainParticipant dpReader,
                                  Dcps.DDS.Publisher publisher, Dcps.DDS.Subscriber subscriber) throws Exception {
        final int ok = Dcps.DDS.RETCODE_OK.value;
        check(BindingSmokeNestedTypeSupport.register(dpWriter, null) == ok, "TypeSupport.register (nested, writer side)");
        check(BindingSmokeNestedTypeSupport.register(dpReader, null) == ok, "TypeSupport.register (nested, reader side)");
        Dcps.DDS.Topic topicW = dpWriter.create_topic("JavaSmokeNested", "BindingSmokeNested", null, null, 0);
        Dcps.DDS.Topic topicR = dpReader.create_topic("JavaSmokeNested", "BindingSmokeNested", null, null, 0);
        check(topicW != null && topicR != null, "create_topic (nested)");
        Dcps.DDS.ContentFilteredTopic cft = dpReader.create_contentfilteredtopic(
            "JavaSmokeNestedCft", topicR, "inner.x = 7", java.util.Collections.emptyList());
        check(cft != null, "create_contentfilteredtopic (nested member)");
        // Transient-local, so what is written before the pair matches arrives.
        Dcps.DDS.DataReaderQos rq = new Dcps.DDS.DataReaderQos();
        subscriber.get_default_datareader_qos(rq);
        rq.get_reliability().set_kind(Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);
        rq.get_durability().set_kind(Dcps.DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS);
        Dcps.DDS.DataWriterQos wq = new Dcps.DDS.DataWriterQos();
        publisher.get_default_datawriter_qos(wq);
        wq.get_reliability().set_kind(Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);
        wq.get_durability().set_kind(Dcps.DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS);
        Dcps.DDS.DataReader rawR = subscriber.create_datareader(cft, rq, null, 0);
        Dcps.DDS.DataWriter rawW = publisher.create_datawriter(topicW, wq, null, 0);
        check(rawR != null && rawW != null, "create nested reader and writer");
        BindingSmokeNestedDataReader reader = new BindingSmokeNestedDataReader(rawR);
        BindingSmokeNestedDataWriter writer = new BindingSmokeNestedDataWriter(rawW);
        for (int x : new int[] { 8, 7 }) {
            Binding_smoke.BindingSmokeInner inner = new Binding_smoke.BindingSmokeInner();
            inner.set_x(x);
            inner.set_tag(x == 7 ? "in" : "out");
            Binding_smoke.BindingSmokeNested sample = new Binding_smoke.BindingSmokeNested();
            sample.set_id(x == 7 ? 2 : 1);
            sample.set_inner(inner);
            check(writer.write(sample, 0L) == ok, "write inner.x = " + x);
        }
        BindingSmokeNestedDataReader.Sample got = null;
        for (int i = 0; i < 100 && (got == null || !got.validData); i++) {
            got = reader.take();
            if (got == null) Thread.sleep(100);
        }
        check(got != null && got.validData, "the nested filter passed a sample");
        check(got.data.get_id() == 2 && got.data.get_inner().get_x() == 7 && "in".equals(got.data.get_inner().get_tag()),
              "the nested filter passed only inner.x = 7, got id " + got.data.get_id());
        check(reader.take() == null, "the nested filter passed nothing else");
        check(subscriber.delete_datareader(rawR) == ok && publisher.delete_datawriter(rawW) == ok, "delete nested endpoints");
        check(dpReader.delete_contentfilteredtopic(cft) == ok, "delete nested ContentFilteredTopic");
        check(dpReader.delete_topic(topicR) == ok && dpWriter.delete_topic(topicW) == ok, "delete nested topics");
    }

    /** A writer whose DATA_REPRESENTATION is {@code version} alone. The
     *  wrapper writes what it offers. */
    static Dcps.DDS.DataWriter writerOf(Dcps.DDS.Publisher publisher, Dcps.DDS.Topic topic, int version) {
        Dcps.DDS.DataWriterQos qos = new Dcps.DDS.DataWriterQos();
        check(publisher.get_default_datawriter_qos(qos) == Dcps.DDS.RETCODE_OK.value, "get_default_datawriter_qos()");
        short id = version == BindingSmokeMutableDataWriter.XCDR2 ? Dcps.DDS.XCDR2_DATA_REPRESENTATION.value : Dcps.DDS.XCDR_DATA_REPRESENTATION.value;
        qos.get_data_representation().set_value(java.util.Collections.singletonList(id));
        Dcps.DDS.DataWriter raw = publisher.create_datawriter(topic, qos, null, 0);
        check(raw != null && raw.get_data_representation() == id, "create_datawriter offers its DATA_REPRESENTATION");
        return raw;
    }

    /** Mutable topics through the wrappers: XCDR1 encodes them as PL_CDR, XCDR2
     *  as PL_CDR2 (XTypes 1.3 §7.4.1.2, §7.4.3.5.3), in the key-only form that
     *  register_instance sends and in the key a written instance keeps, which
     *  the type support projects from the whole sample. */
    static void checkMutableTopics(Dcps.DDS.DomainParticipant dp, Dcps.DDS.Publisher publisher,
                                   int version, byte encap, byte[] emptyKey) {
        final int ok = Dcps.DDS.RETCODE_OK.value;
        byte[][] out = new byte[1][];
        boolean[] keyOnly = new boolean[1];
        String suffix = "-xcdr" + version;
        Dcps.DDS.Topic topic = dp.create_topic("JavaSmokeMutable" + suffix, "BindingSmokeMutable", null, null, 0);
        check(topic != null, "create_topic (mutable" + suffix + ")");
        Dcps.DDS.DataWriter raw = writerOf(publisher, topic, version);
        BindingSmokeMutableDataWriter writer = new BindingSmokeMutableDataWriter(raw);
        check(writer.xcdrVersion() == version, "the wrapper writes its writer's offer" + suffix);

        Binding_smoke.BindingSmokeMutable key = new Binding_smoke.BindingSmokeMutable();
        key.set_id(9);
        long registered = writer.register_instance(key);
        check(registered != 0, "mutable register_instance()" + suffix);
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueWriter(raw, registered, out, keyOnly) == ok, "mutable getKeyValueWriter()" + suffix);
        byte[] kept = out[0];
        check(keyOnly[0] && kept[1] == encap, "mutable key-only encapsulation" + suffix);
        if (version == BindingSmokeMutableDataWriter.XCDR1)
            check(kept[kept.length - 4] == 0x02 && kept[kept.length - 3] == 0x7f, "XCDR1 mutable key ends with PID_LIST_END");

        Binding_smoke.BindingSmokeMutable sample = new Binding_smoke.BindingSmokeMutable();
        sample.set_id(10);
        sample.set_label("java-mutable");
        check(writer.write(sample, 0L) == 0, "mutable write()" + suffix);
        long written = writer.lookup_instance(sample);
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueWriter(raw, written, out, keyOnly) == ok, "written mutable getKeyValueWriter()" + suffix);
        check(keyOnly[0] && out[0][1] == encap, "a written mutable instance keeps its projected key" + suffix);
        Binding_smoke.BindingSmokeMutable holder = new Binding_smoke.BindingSmokeMutable();
        holder.set_label("kept");
        check(writer.get_key_value(holder, written) == ok && holder.get_id() == 10 && "kept".equals(holder.get_label()),
                "mutable get_key_value() filled the key, and only the key" + suffix);

        Dcps.DDS.Topic keylessTopic = dp.create_topic("JavaSmokeMutableKeyless" + suffix, "BindingSmokeMutableKeyless", null, null, 0);
        check(keylessTopic != null, "create_topic (mutable keyless" + suffix + ")");
        Dcps.DDS.DataWriter keylessRaw = writerOf(publisher, keylessTopic, version);
        BindingSmokeMutableKeylessDataWriter keyless = new BindingSmokeMutableKeylessDataWriter(keylessRaw);
        check(keyless.xcdrVersion() == version, "the keyless wrapper writes its writer's offer" + suffix);
        long only = keyless.register_instance(new Binding_smoke.BindingSmokeMutableKeyless());
        check(only != 0, "mutable keyless register_instance()" + suffix);
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueWriter(keylessRaw, only, out, keyOnly) == ok, "mutable keyless getKeyValueWriter()" + suffix);
        check(keyOnly[0] && java.util.Arrays.equals(out[0], emptyKey), "mutable keyless key is an empty mutable frame" + suffix);

        check(publisher.delete_datawriter(raw) == 0 && publisher.delete_datawriter(keylessRaw) == 0, "delete_datawriter (mutable" + suffix + ")");
        check(dp.delete_topic(topic) == 0 && dp.delete_topic(keylessTopic) == 0, "delete_topic (mutable" + suffix + ")");
    }

    static void checkGeneratedConstruction() {
        int ok = Dcps.DDS.RETCODE_OK.value;
        Dcps.DDS.WaitSet ws = Dcps.DDS.WaitSet.create();
        Dcps.DDS.GuardCondition gc = Dcps.DDS.GuardCondition.create();
        check(ws != null && gc != null, "WaitSet.create()/GuardCondition.create() returned non-null");
        check(ws.attach_condition(gc) == ok, "attach_condition() of a created GuardCondition");
        check(gc.set_trigger_value(true) == ok, "set_trigger_value(true)");
        Dcps.DDS.Duration_t timeout = new Dcps.DDS.Duration_t();
        timeout.set_sec(1);
        java.util.ArrayList<Dcps.DDS.Condition> active = new java.util.ArrayList<>();
        check(ws.wait(active, timeout) == ok, "wait() on a triggered GuardCondition");
        check(active.size() == 1 && active.get(0) == gc, "wait() returns the GuardCondition object that was attached");
        java.util.ArrayList<Dcps.DDS.Condition> attached = new java.util.ArrayList<>();
        check(ws.get_conditions(attached) == ok && attached.size() == 1 && attached.get(0) == gc,
              "get_conditions() returns the GuardCondition object that was attached");
        check(gc.set_trigger_value(false) == ok, "set_trigger_value(false)");
        timeout.set_sec(0);
        check(ws.wait(active, timeout) == Dcps.DDS.RETCODE_TIMEOUT.value && active.isEmpty(),
              "a timed-out wait() leaves no conditions");
        check(gc.destroy() == ok, "GuardCondition.destroy()");
        check(gc.destroy() == Dcps.DDS.RETCODE_ALREADY_DELETED.value, "a second destroy() is refused");
        ws.close();
    }

    // A factory of one's own is AutoCloseable and owned: its strict destroy()
    // refuses while a participant remains, and close() deletes it. The
    // process-wide factory is borrowed: one wrapper until delete_instance(),
    // which refuses while it has participants.
    static void checkFactoryConstruction(int domain) {
        int ok = Dcps.DDS.RETCODE_OK.value;
        int refused = Dcps.DDS.RETCODE_PRECONDITION_NOT_MET.value;
        try (Zzdds.zzdds.DomainParticipantFactory own = Zzdds.zzdds.DomainParticipantFactory.create()) {
            check(own != null, "zzdds DomainParticipantFactory.create() returned non-null");
            check(own.create_participant(domain, null, null, 0) != null, "create_participant on an own factory");
            check(own.destroy() == refused, "destroy() refuses a factory with a participant");
        }
        check(Dcps.DDS.DomainParticipantFactory.delete_instance() == ok, "delete_instance() with no instance");
        Dcps.DDS.DomainParticipantFactory inst = Dcps.DDS.DomainParticipantFactory.get_instance();
        check(inst != null, "get_instance() returned non-null");
        check(Dcps.DDS.DomainParticipantFactory.get_instance() == inst, "get_instance() returns the same wrapper");
        check(inst.create_participant(domain, null, null, 0) != null, "create_participant on the process-wide factory");
        check(Dcps.DDS.DomainParticipantFactory.delete_instance() == refused, "delete_instance() refuses while a participant remains");
        check(inst.delete_contained_entities() == ok, "delete_contained_entities() on the process-wide factory");
        check(Dcps.DDS.DomainParticipantFactory.delete_instance() == ok, "delete_instance()");
    }

    // A runtime of one's own: a manual one runs the factory's participants
    // only in drive(). The factory's getter hands back the owner's object;
    // closing the owner releases only its hold, so the factory keeps the
    // runtime until it lets go, and the last participant's deletion
    // finishes it.
    static void checkExecutionRuntime(int domain) {
        int ok = Dcps.DDS.RETCODE_OK.value;
        Zzdds.zzdds.RuntimeConfig cfg = new Zzdds.zzdds.RuntimeConfig();
        cfg.set_hosted_workers(0);
        check(Zzdds.zzdds.ExecutionRuntime.create(cfg) == null, "ExecutionRuntime.create() refuses a hosted runtime without workers");
        cfg.set_mode(Zzdds.zzdds.RuntimeMode.RUNTIME_MODE_MANUAL);
        try (Zzdds.zzdds.DomainParticipantFactory own = Zzdds.zzdds.DomainParticipantFactory.create()) {
            Zzdds.zzdds.ExecutionRuntime rt = Zzdds.zzdds.ExecutionRuntime.create(cfg);
            check(rt != null, "ExecutionRuntime.create()");
            check(rt.get_mode() == Zzdds.zzdds.RuntimeMode.RUNTIME_MODE_MANUAL, "the runtime is manual");
            check(own.set_default_runtime(rt) == ok, "set_default_runtime()");
            check(own.get_default_runtime() == rt, "get_default_runtime() returns the owner's object");
            Dcps.DDS.DomainParticipant w = own.create_participant(domain, null, null, 0);
            Dcps.DDS.DomainParticipant r = own.create_participant(domain, null, null, 0);
            check(w != null && r != null, "participants on the runtime");
            Dcps.DDS.Topic tw = w.create_topic("JavaRuntime", "JavaRuntimeType", null, null, 0);
            Dcps.DDS.Topic tr = r.create_topic("JavaRuntime", "JavaRuntimeType", null, null, 0);
            Dcps.DDS.DataWriter writer = w.create_publisher(null, null, 0).create_datawriter(tw, null, null, 0);
            Dcps.DDS.DataReader reader = r.create_subscriber(null, null, 0).create_datareader(tr, null, null, 0);
            check(writer != null && reader != null, "writer and reader on the runtime");
            Zzdds.zzdds.DriveResult result = new Zzdds.zzdds.DriveResult();
            Dcps.DDS.PublicationMatchedStatus status = new Dcps.DDS.PublicationMatchedStatus();
            for (int i = 0; status.get_current_count() == 0; ++i) {
                check(i < 1000, "the pair matched while driven within 20 s");
                check(rt.drive(64, new Dcps.DDS.Duration_t(0, 20000000), result) == ok, "drive()");
                check(writer.get_publication_matched_status(status) == ok, "get_publication_matched_status()");
            }
            check(rt.destroy() == Dcps.DDS.RETCODE_PRECONDITION_NOT_MET.value, "destroy() refuses while the runtime is in use");
            rt.close();
            check(own.get_default_runtime().get_state() == Zzdds.zzdds.RuntimeState.RUNTIME_STATE_RUNNING, "the factory keeps a closed owner's runtime");
            check(own.set_default_runtime(null) == ok, "set_default_runtime(null)");
            check(own.get_default_runtime() == null, "get_default_runtime() after deselecting");
            check(w.delete_contained_entities() == ok && r.delete_contained_entities() == ok, "delete_contained_entities()");
        }
    }

    // A loan outlives the cascade that deletes its writer: closing the owner
    // deletes the writer, whose wrapper still returns the loan, freeing it.
    static void checkLoanOutlivesCascade(int domain) {
        Dcps.DDS.DataWriter loaned;
        java.nio.ByteBuffer loan;
        try (Zzdds.zzdds.DomainParticipantFactory own = Zzdds.zzdds.DomainParticipantFactory.create()) {
            Dcps.DDS.DomainParticipant dp = own.create_participant(domain, null, null, 0);
            check(dp != null, "create_participant for the loan cascade");
            Dcps.DDS.Topic t = dp.create_topic("JavaLoanCascade", "JavaLoanCascadeType", null, null, 0);
            Dcps.DDS.Publisher p = dp.create_publisher(null, null, 0);
            check(t != null && p != null, "create_topic/create_publisher for the loan cascade");
            loaned = p.create_datawriter(t, null, null, 0);
            check(loaned != null, "create_datawriter for the loan cascade");
            loan = loaned.loan_raw(4);
            check(loan != null, "loan_raw() before the cascade");
        }
        check(loaned.get_publisher() == null, "a writer deleted with a loan out has no publisher");
        check(loaned.assert_liveliness() == Dcps.DDS.RETCODE_ALREADY_DELETED.value, "a writer deleted with a loan out refuses other operations");
        check(loaned.return_loan_raw(loan) == Dcps.DDS.RETCODE_OK.value, "return_loan_raw() after the cascade");
    }

    // zzdds::DomainParticipant's discovery status: without the broker,
    // DISABLED, and the readiness wait UNSUPPORTED.
    static void checkDiscoveryStatus(Dcps.DDS.DomainParticipant participant) {
        Zzdds.zzdds.DomainParticipant zdp =
            (Zzdds.zzdds.DomainParticipant) io.zzdds.runtime.ZzddsRuntime.asZzddsParticipant(participant);
        check(zdp != null, "asZzddsParticipant() returned non-null");
        Zzdds.zzdds.DiscoveryStatus status = new Zzdds.zzdds.DiscoveryStatus();
        status.set_revision(99);
        check(zdp.get_discovery_status(status) == Dcps.DDS.RETCODE_OK.value, "get_discovery_status()");
        check(status.get_phase() == Zzdds.zzdds.DiscoveryPhase.DISCOVERY_DISABLED, "status phase DISABLED");
        check(status.get_current_failure() == Zzdds.zzdds.DiscoveryFailure.DISCOVERY_NO_FAILURE, "status failure NO_FAILURE");
        check(status.get_view() == Zzdds.zzdds.BrokerViewPolicy.BROKER_VIEW_ALL, "status view ALL");
        check(status.get_revision() == 0 && !status.get_ready() && !status.get_has_session(), "status revision 0, not ready, no session");
        check(zdp.wait_discovery_ready(new Dcps.DDS.Duration_t(0, 0)) == Dcps.DDS.RETCODE_UNSUPPORTED.value,
              "wait_discovery_ready() without the broker is UNSUPPORTED");
        System.out.println("  DomainParticipant.get_discovery_status / wait_discovery_ready: OK");

        // The listener is told the status once installed: DISABLED here.
        final java.util.concurrent.CountDownLatch told = new java.util.concurrent.CountDownLatch(1);
        final Zzdds.zzdds.DiscoveryStatus[] seen = new Zzdds.zzdds.DiscoveryStatus[1];
        final Dcps.DDS.DomainParticipant[] seenParticipant = new Dcps.DDS.DomainParticipant[1];
        Zzdds.zzdds.DiscoveryStatusListener listener = (p, s) -> {
            if (seen[0] == null) {
                seen[0] = s;
                seenParticipant[0] = p;
                told.countDown();
            }
        };
        check(zdp.set_discovery_listener(listener) == Dcps.DDS.RETCODE_OK.value, "set_discovery_listener()");
        try {
            check(told.await(10, java.util.concurrent.TimeUnit.SECONDS), "discovery status listener called within 10s");
        } catch (InterruptedException e) {
            throw new RuntimeException(e);
        }
        check(seen[0].get_phase() == Zzdds.zzdds.DiscoveryPhase.DISCOVERY_DISABLED && seen[0].get_revision() == 0,
              "discovery status listener told DISABLED");
        check(seenParticipant[0] != null && seenParticipant[0].get_domain_id() == participant.get_domain_id(),
              "discovery status listener got its participant");
        check(zdp.get_discovery_listener() == listener, "get_discovery_listener() returns the listener");
        check(zdp.set_discovery_listener(null) == Dcps.DDS.RETCODE_OK.value, "set_discovery_listener(null)");
        check(zdp.get_discovery_listener() == null, "get_discovery_listener() after removal is null");
        System.out.println("  DomainParticipant.set_discovery_listener: OK");
    }

    /** ZzddsRuntime passes strings as standard UTF-8, as the generated bridges do,
     *  so a name above U+FFFF means the same thing to both. */
    static void checkStandardUtf8(Dcps.DDS.DomainParticipant dp, Dcps.DDS.Publisher publisher) throws Exception {
        String typeName = "BindingSmokeBlob\uD83D\uDE00";
        check(BindingSmokeBlobTypeSupport.register(dp, typeName) == 0, "TypeSupport.register under a type name with an emoji");
        Dcps.DDS.Topic topic = dp.create_topic("JavaSmokeEmoji", typeName, null, null, 0);
        Dcps.DDS.DataWriter raw = publisher.create_datawriter(topic, null, null, 0);
        check(topic != null && raw != null, "create_topic/create_datawriter (emoji type name)");
        Binding_smoke.BindingSmokeBlob blob = new Binding_smoke.BindingSmokeBlob();
        blob.set_id(5);
        check(new BindingSmokeBlobDataWriter(raw).write(blob, 0L) == 0, "write() (emoji type name)");
        // The writer finds the registration's key projection by its topic's type name.
        long handle = io.zzdds.runtime.ZzddsRuntime.lookupInstanceWriterRaw(raw, blob.computeKeyHash());
        byte[][] out = new byte[1][];
        boolean[] keyOnly = new boolean[1];
        check(io.zzdds.runtime.ZzddsRuntime.getKeyValueWriter(raw, handle, out, keyOnly) == 0 && out[0] != null && keyOnly[0],
            "a writer of the type registered under a name with an emoji keeps key-only CDR");
        check(publisher.delete_datawriter(raw) == 0 && dp.delete_topic(topic) == 0, "delete_datawriter/delete_topic (emoji type name)");
        // Runs the conversion only: zzdds keeps whatever name it is given.
        check(io.zzdds.runtime.ZzddsRuntime.registerTypeMetadata(dp, typeName,
                Binding_smoke.BindingSmokeBlob.typeInformation(), Binding_smoke.BindingSmokeBlob.typeObjects()) == 0,
            "registerTypeMetadata under a type name with an emoji");

        // On Unix, Java names files in the locale's encoding; Windows takes UTF-16.
        boolean windows = System.getProperty("os.name", "").startsWith("Windows");
        if (!windows && !"UTF-8".equalsIgnoreCase(System.getProperty("sun.jnu.encoding", ""))) {
            System.out.println("  (skipped configureFromFile with an emoji path: locale is not UTF-8)");
            return;
        }
        java.nio.file.Path dir = java.nio.file.Files.createTempDirectory("zzdds-\uD83D\uDE00");
        java.nio.file.Path file = dir.resolve("process.toml");
        try {
            java.nio.file.Files.createFile(file);
            // The file is read before the config already in place refuses it
            // (zzdds logs an AlreadyConfigured warning), so on Unix a path that
            // reached zzdds misencoded would give ERROR instead. Windows decodes
            // either encoding to the same UTF-16, so there it checks the round trip.
            check(io.zzdds.runtime.ZzddsRuntime.configureFromFile(file.toString())
                    == Dcps.DDS.RETCODE_PRECONDITION_NOT_MET.value, "configureFromFile() reads a path with an emoji");
        } finally {
            // Best effort: a scanner holding the file mustn't fail the smoke.
            try {
                java.nio.file.Files.deleteIfExists(file);
                java.nio.file.Files.deleteIfExists(dir);
            } catch (java.io.IOException e) {
                System.out.println("  (left " + dir + " behind: " + e + ")");
            }
        }
    }

    public static void main(String[] args) throws Exception {
        System.out.println("Java binding smoke test:");
        checkGeneratedConstruction();
        checkFactoryConstruction(0);
        checkLoanOutlivesCascade(0);
        checkExecutionRuntime(0);
        System.out.println("  a manual runtime of one's own runs participants in drive(): OK");

        Dcps.DDS.DomainParticipantFactory factory =
            io.zzdds.ext.Zzdds.zzdds.DomainParticipantFactory.create();
        check(factory != null, "DomainParticipantFactory.create() returned non-null");

        Dcps.DDS.DomainParticipant dpWriter = factory.create_participant(0, null, null, 0);
        Dcps.DDS.DomainParticipant dpReader = factory.create_participant(0, null, null, 0);
        check(dpWriter != null && dpReader != null, "create_participant() returned non-null");
        checkDiscoveryStatus(dpWriter);

        check(BindingSmokeStatusTypeSupport.register(dpWriter, null) == 0, "TypeSupport.register (writer side)");
        check(io.zzdds.runtime.ZzddsRuntime.registerTypeSupport(dpReader, "BindingSmokeStatus", StatusSupport.class) == 0,
              "register instrumented reader support");
        // The batch checks test the generated getter's contract; Java's auto
        // reads through the type's TypeObjects instead.
        check(io.zzdds.runtime.ZzddsRuntime.setTypeFieldAccess(dpReader, "BindingSmokeStatus",
                io.zzdds.runtime.ZzddsRuntime.FIELD_ACCESS_GENERATED) == 0, "the generated getter first");
        // Registrations are immutable, and every one validates its samples.
        check(io.zzdds.runtime.ZzddsRuntime.registerTypeSupport(dpReader, "BindingSmokeStatus", StatusSupport.class) != 0,
              "a second registration of the type is refused");
        try {
            io.zzdds.runtime.ZzddsRuntime.registerTypeSupport(dpReader, "Unchecked", Object.class);
            check(false, "a class without processSampleFromCdr registers");
        } catch (NoSuchMethodError expected) {
        }
        check(io.zzdds.runtime.ZzddsRuntime.registerTypeMetadata(dpReader, "BindingSmokeStatus",
              Binding_smoke.BindingSmokeStatus.typeInformation(), Binding_smoke.BindingSmokeStatus.typeObjects()) == 0,
              "register reader metadata");

        Dcps.DDS.Topic topicWriter = dpWriter.create_topic("JavaSmokeTopic", "BindingSmokeStatus", null, null, 0);
        Dcps.DDS.Topic topicReader = dpReader.create_topic("JavaSmokeTopic", "BindingSmokeStatus", null, null, 0);
        check(topicWriter != null && topicReader != null, "create_topic() returned non-null");

        Dcps.DDS.Publisher publisher = dpWriter.create_publisher(null, null, 0);
        Dcps.DDS.Subscriber subscriber = dpReader.create_subscriber(null, null, 0);
        check(publisher != null && subscriber != null, "create_publisher/create_subscriber() returned non-null");

        // RELIABLE on both sides: this test's whole point is "can we
        // reliably get the data", and a RELIABLE reader can't match a
        // BEST_EFFORT writer at all (QoS offered/requested incompatibility)
        // — see zzdds/src/dcps/qos_match.zig.
        Dcps.DDS.DataWriterQos writerQos = new Dcps.DDS.DataWriterQos();
        publisher.get_default_datawriter_qos(writerQos);
        writerQos.get_reliability().set_kind(Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);

        // Narrow to zzdds's own extension views to reach create_datawriter_ex /
        // create_datareader_ex: the extended listeners are installed as the
        // entities are created, so no match during creation is missed.
        Zzdds.zzdds.Publisher zdPublisher =
            (Zzdds.zzdds.Publisher) io.zzdds.runtime.ZzddsRuntime.asZzddsPublisher(publisher);
        Zzdds.zzdds.Subscriber zdSubscriber =
            (Zzdds.zzdds.Subscriber) io.zzdds.runtime.ZzddsRuntime.asZzddsSubscriber(subscriber);
        check(zdPublisher != null && zdSubscriber != null, "asZzddsPublisher/asZzddsSubscriber() returned non-null");

        final CountDownLatch readerReady = new CountDownLatch(1);
        final CountDownLatch writerReady = new CountDownLatch(1);
        final CountDownLatch dataAvailable = new CountDownLatch(1);
        final AtomicInteger dataCount = new AtomicInteger();

        final CountDownLatch readerMatched = new CountDownLatch(1);
        final CountDownLatch writerMatched = new CountDownLatch(1);
        // Protocol-ready RELIABLE readiness signal — deliberately not
        // on_publication_matched (fires on bare SEDP discovery, before the
        // reader can actually receive anything reliably). See
        // zzdds/idl/zzdds.idl's DataWriterListenerEx doc comment.
        Zzdds.zzdds.DataWriterListenerEx writerListener = new Zzdds.zzdds.DataWriterListenerEx() {
            public void on_offered_deadline_missed(Dcps.DDS.DataWriter w, Dcps.DDS.OfferedDeadlineMissedStatus s) {}
            public void on_offered_incompatible_qos(Dcps.DDS.DataWriter w, Dcps.DDS.OfferedIncompatibleQosStatus s) {}
            public void on_liveliness_lost(Dcps.DDS.DataWriter w, Dcps.DDS.LivelinessLostStatus s) {}
            public void on_publication_matched(Dcps.DDS.DataWriter w, Dcps.DDS.PublicationMatchedStatus s) {}
            public void on_reliable_reader_ready(int readerHandle, boolean isReady) {
                if (isReady) readerReady.countDown();
            }
            public void on_reader_match_changed(int readerHandle, boolean matched) {
                if (matched) readerMatched.countDown();
            }
        };
        Dcps.DDS.DataWriter rawWriter = zdPublisher.create_datawriter_ex(topicWriter, writerQos, writerListener, 0xFFFFFFFF);
        check(rawWriter != null, "create_datawriter_ex() returned non-null");
        // The writer still narrows to its own extension view (set_listener_ex etc.).
        check(io.zzdds.runtime.ZzddsRuntime.asZzddsDataWriter(rawWriter) != null, "asZzddsDataWriter() returned non-null");

        Dcps.DDS.DataReaderQos readerQos = new Dcps.DDS.DataReaderQos();
        subscriber.get_default_datareader_qos(readerQos);
        readerQos.get_reliability().set_kind(Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);

        Zzdds.zzdds.DataReaderListenerEx listener = new Zzdds.zzdds.DataReaderListenerEx() {
            public void on_requested_deadline_missed(Dcps.DDS.DataReader r, Dcps.DDS.RequestedDeadlineMissedStatus s) {}
            public void on_requested_incompatible_qos(Dcps.DDS.DataReader r, Dcps.DDS.RequestedIncompatibleQosStatus s) {}
            public void on_sample_rejected(Dcps.DDS.DataReader r, Dcps.DDS.SampleRejectedStatus s) {}
            public void on_liveliness_changed(Dcps.DDS.DataReader r, Dcps.DDS.LivelinessChangedStatus s) {}
            public void on_data_available(Dcps.DDS.DataReader r) { dataCount.incrementAndGet(); dataAvailable.countDown(); }
            public void on_subscription_matched(Dcps.DDS.DataReader r, Dcps.DDS.SubscriptionMatchedStatus s) {}
            public void on_sample_lost(Dcps.DDS.DataReader r, Dcps.DDS.SampleLostStatus s) {}
            public void on_reliable_writer_ready(int writerHandle, boolean isReady) {
                if (isReady) writerReady.countDown();
            }
            public void on_writer_match_changed(int writerHandle, boolean matched) {
                if (matched) writerMatched.countDown();
            }
        };

        Dcps.DDS.DataReader rawReader = zdSubscriber.create_datareader_ex(topicReader, readerQos, listener, 0xFFFFFFFF);
        check(rawReader != null, "create_datareader_ex() returned non-null");

        check(readerMatched.await(20, TimeUnit.SECONDS), "on_reader_match_changed fired within 20s");
        check(writerMatched.await(20, TimeUnit.SECONDS), "on_writer_match_changed fired within 20s");
        check(readerReady.await(20, TimeUnit.SECONDS), "on_reliable_reader_ready fired within 20s (real UDP discovery + RELIABLE handshake)");
        System.out.println("  reliable reader ready: OK");
        check(writerReady.await(20, TimeUnit.SECONDS), "on_reliable_writer_ready fired within 20s");
        System.out.println("  reliable writer ready: OK");

        BindingSmokeStatusDataWriter writer = new BindingSmokeStatusDataWriter(rawWriter);
        BindingSmokeStatusDataReader reader = new BindingSmokeStatusDataReader(rawReader);

        Binding_smoke.BindingSmokeStatus sample = new Binding_smoke.BindingSmokeStatus();
        sample.set_id(7);
        sample.set_count(42);
        sample.set_label("java-smoke");

        check(writer.write(sample, 0L) == 0, "writer.write() rc == 0");

        check(dataAvailable.await(10, TimeUnit.SECONDS), "on_data_available fired within 10s");
        System.out.println("  listener fired: OK");

        checkFilterBatch(rawReader, sample);
        BindingSmokeStatusDataReader.Sample got = null;
        for (int i = 0; i < 50 && got == null; i++) {
            got = reader.take();
            if (got == null) Thread.sleep(100);
        }
        check(got != null, "reader.take() returned a sample");
        check(got.validData, "sample has valid data");
        check(got.data.get_id() == 7, "id round-tripped");
        check(got.data.get_count() == 42, "count round-tripped");
        check("java-smoke".equals(got.data.get_label()), "label round-tripped");
        check(StatusSupport.processed > 0, "the reader validated the sample through processSampleFromCdr");
        System.out.println("  round-tripped sample: id=" + got.data.get_id()
            + " count=" + got.data.get_count() + " label=" + got.data.get_label());

        // One native context per Java listener object, shared by all of its
        // registrations and released once per registration: registering
        // `listener` on a second reader and deleting that reader drops one
        // reference, leaving the first reader's registration working (the
        // dispose below still reaches on_data_available).
        Dcps.DDS.DataReader second = subscriber.create_datareader(topicReader, readerQos, null, 0);
        check(second != null, "second create_datareader() returned non-null");
        check(second.set_listener(listener, Dcps.DDS.DATA_AVAILABLE_STATUS.value) == 0, "set_listener() of an already-registered listener rc == 0");
        check(second.get_listener() == listener, "get_listener() returns the installed listener object");
        check(subscriber.delete_datareader(second) == 0, "delete_datareader(second) rc == 0");
        // The core reports the freed handle and the binding retires the
        // wrapper: it no longer reaches the core.
        check(second.enable() == Dcps.DDS.RETCODE_ALREADY_DELETED.value, "a deleted reader's enable() returns ALREADY_DELETED");
        check(second.get_listener() == null, "a deleted reader has no listener");
        final int dataBeforeDispose = dataCount.get();

        // Sanity/link-level regression guard for zidl PR #39's Greptile
        // MUST-FIX (StatusCondition.get_entity() returning a bare DDS.Entity
        // instead of the real concrete type) and the zzdds-side companion
        // fix it required (extensions.zig's DDS_Entity_as_DDS_* checked
        // downcasts -- previously declared in dcps.h but never defined,
        // caught as an UnsatisfiedLinkError at JNI load, not a compile
        // error). dpWriter's handle is already cache-populated (by
        // create_participant's own concrete box) by the time get_entity()
        // runs here, so this specific call doesn't exercise the
        // first-ever-box-through-the-bare-type miss the bug actually needed
        // -- verified separately via a GC/weak-ref-forced cache-miss
        // reproduction (deliberately re-broken and confirmed to throw
        // ClassCastException, then confirmed fixed), not committed here
        // since it's inherently GC-timing-dependent. This check still earns
        // its place: it's what actually caught the real DDS_Entity_as_DDS_*
        // link failure above, and confirms the Entity-family narrowing
        // conversions are wired correctly end-to-end.
        Dcps.DDS.StatusCondition sc = dpWriter.get_statuscondition();
        check(sc != null, "get_statuscondition() returned non-null");
        Dcps.DDS.Entity entityView = sc.get_entity();
        check(entityView != null, "StatusCondition.get_entity() returned non-null");
        Dcps.DDS.DomainParticipant dpFromEntity = (Dcps.DDS.DomainParticipant) entityView;
        check(dpFromEntity == dpWriter, "get_entity() boxed the SAME identity-cached DomainParticipant, not a bare Entity");
        System.out.println("  StatusCondition.get_entity() most-derived box: OK");

        // Regression coverage for the generic loan_raw/publish_loan_raw JNI
        // bridge (java.zig's isWriteLoanBufferOp) that writer.write() above
        // already exercises implicitly: a real, previously-unexercised bug
        // in the generic per-op codegen lost the loaned native buffer's
        // identity across the loan_raw()->publish_loan_raw() call pair
        // (Java's normal List<Byte> marshaling copies through a *fresh*
        // native buffer on every JNI boundary crossing), leaking both the
        // buffer and the writer's outstanding-loan count permanently --
        // confirmed by generating and reading the actual JNI bridge output
        // before the fix existed. Fixed via java.nio.ByteBuffer
        // (NewDirectByteBuffer/GetDirectBufferAddress correctly preserve
        // that identity). dispose()'s key-only branch exercises writeViaLoan
        // with keyOnly=true (a different toPayload() call than write()'s);
        // delete_datawriter() succeeding afterward is the real regression
        // check for the leak -- it would return PRECONDITION_NOT_MET forever
        // if any prior loan_raw call's outstanding-loan count was never
        // cleared.
        check(writer.dispose(sample, 0L) == 0, "writer.dispose() rc == 0");
        // Wait for the listener before taking: a take() that consumes the
        // sample first clears DATA_AVAILABLE, and the core then skips the
        // callback.
        for (int i = 0; i < 50 && dataCount.get() == dataBeforeDispose; i++) Thread.sleep(100);
        check(dataCount.get() > dataBeforeDispose, "the listener still fires after its other registration was released");
        BindingSmokeStatusDataReader.Sample disposed = null;
        for (int i = 0; i < 50 && disposed == null; i++) {
            disposed = reader.take();
            if (disposed == null) Thread.sleep(100);
        }
        check(disposed != null, "reader.take() returned the dispose sample");
        check(!disposed.validData, "dispose sample has valid_data == false");
        check(disposed.instanceState == Dcps.DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE.value,
            "dispose sample instance_state == NOT_ALIVE_DISPOSED_INSTANCE_STATE");
        System.out.println("  writer.dispose() via loan path: OK");
        System.out.println("  listener shared by two readers, one deleted: OK");

        checkGetKeyValue(rawWriter, rawReader, writer, reader, sample, got.instanceHandle, dpWriter, publisher);
        // Type metadata reaches zzdds, which refuses bytes that don't parse.
        check(io.zzdds.runtime.ZzddsRuntime.registerTypeMetadata(dpWriter, "JavaSmokeMetadata", new byte[] {1, 2, 3}, new byte[] {4, 5, 6})
                == Dcps.DDS.RETCODE_BAD_PARAMETER.value, "unparsable type metadata rejected");
        System.out.println("  get_key_value: return codes, key-only storage, key holders: OK");
        checkStandardUtf8(dpWriter, publisher);
        System.out.println("  runtime strings above U+FFFF reach zzdds as standard UTF-8: OK");

        checkOneIdentity(zdSubscriber, topicReader, readerQos, writer, sample);
        System.out.println("  one listener object runs one callback at a time across readers: OK");
        checkRejectedRegistrations(zdPublisher, topicWriter, writerQos);
        System.out.println("  rejected listener registrations are released: OK");
        checkFailingChildListener(dpWriter, publisher, dpReader);
        System.out.println("  a throwing child listener makes notify_datareaders return ERROR: OK");
        checkNestedFilter(dpWriter, dpReader, publisher, subscriber);
        System.out.println("  ContentFilteredTopic on a nested member: OK");

        int deleteRc = publisher.delete_datawriter(rawWriter);
        check(deleteRc == 0, "delete_datawriter() rc == 0 (would be PRECONDITION_NOT_MET if any loan_raw call above leaked its outstanding-loan count)");
        System.out.println("  delete_datawriter() after loan-backed writes: OK (no outstanding-loan leak)");

        // zzdds::ContentFilteredTopic.set_filter_expression changes the filter
        // expression in place (DDS only allows changing its parameters).
        Dcps.DDS.ContentFilteredTopic cft = dpReader.create_contentfilteredtopic(
            "JavaSmokeFiltered", topicReader, "id > 10", java.util.Collections.emptyList());
        check(cft != null, "create_contentfilteredtopic() returned non-null");
        Zzdds.zzdds.ContentFilteredTopic zCft =
            (Zzdds.zzdds.ContentFilteredTopic) io.zzdds.runtime.ZzddsRuntime.asZzddsContentFilteredTopic(cft);
        check(zCft != null, "asZzddsContentFilteredTopic() returned non-null");
        check(zCft.set_filter_expression("id < %0", java.util.Arrays.asList("5")) == 0,
              "set_filter_expression() rc == 0");
        check("id < %0".equals(cft.get_filter_expression()), "get_filter_expression() reports the new expression");
        check(zCft.set_filter_expression("id < < 5", java.util.Collections.emptyList())
                  == Dcps.DDS.RETCODE_BAD_PARAMETER.value,
              "malformed expression rejected with BAD_PARAMETER");
        check("id < %0".equals(cft.get_filter_expression()), "rejected expression left the filter unchanged");
        check(zCft.set_filter_expression(
            "u = 18446744073709551615 AND f32 = 3.14159 AND ld > 1.0 AND w = 'caf\u00e9'",
            java.util.Collections.emptyList()) == 0,
            "set_filter_expression() with u64/f32/f128/UTF-8 rc == 0");
        io.zidl.cdr.Float128 onePlusEps = new io.zidl.cdr.Float128(0x3fff000000000000L, 1L);
        io.zidl.cdr.Float128 exactOne = new io.zidl.cdr.Float128(0x3fff000000000000L, 0L);
        java.math.BigInteger u64Max = new java.math.BigInteger("18446744073709551615");
        check(io.zzdds.runtime.ZzddsRuntime.cftMatchSample(cft, name -> {
            if ("u".equals(name)) return u64Max;
            if ("f32".equals(name)) return Float.valueOf(3.14159f);
            if ("ld".equals(name)) return onePlusEps;
            if ("w".equals(name)) return "caf\u00e9";
            return null;
        }), "cftMatchSample matches BigInteger u64, Float f32, lossless Float128, and UTF-8 string");
        check(!io.zzdds.runtime.ZzddsRuntime.cftMatchSample(cft, name -> {
            if ("u".equals(name)) return u64Max;
            if ("f32".equals(name)) return Float.valueOf(3.14159f);
            if ("ld".equals(name)) return exactOne;
            if ("w".equals(name)) return "caf\u00e9";
            return null;
        }), "cftMatchSample distinguishes Float128 1.0 from 1.0 + 2^-112");
        boolean accessorThrew = false;
        try {
            io.zzdds.runtime.ZzddsRuntime.cftMatchSample(cft, name -> {
                throw new IllegalStateException("boom");
            });
        } catch (IllegalStateException ex) {
            accessorThrew = "boom".equals(ex.getMessage());
        }
        check(accessorThrew, "cftMatchSample propagates exception thrown by FieldAccessor");
        check(dpReader.delete_contentfilteredtopic(cft) == 0, "delete_contentfilteredtopic() rc == 0");
        System.out.println("  ContentFilteredTopic.set_filter_expression: OK");

        // Entities a cascading delete takes never pass through the binding;
        // their wrappers are retired all the same, and a new entity gets a
        // wrapper of its own even at a reused address.
        check(rawWriter.enable() == Dcps.DDS.RETCODE_ALREADY_DELETED.value, "a deleted writer's enable() returns ALREADY_DELETED");
        Dcps.DDS.Subscriber extraSub = dpReader.create_subscriber(null, null, 0);
        Dcps.DDS.DataReader extraReader = extraSub.create_datareader(topicReader, readerQos, null, 0);
        check(extraReader != null, "extra create_datareader() returned non-null");
        check(extraSub.delete_contained_entities() == 0, "delete_contained_entities() rc == 0");
        check(extraReader.enable() == Dcps.DDS.RETCODE_ALREADY_DELETED.value,
              "a reader deleted by its subscriber's delete_contained_entities() is retired");
        Dcps.DDS.DataReader nextReader = extraSub.create_datareader(topicReader, readerQos, null, 0);
        check(nextReader != null && nextReader != extraReader, "a new reader gets a wrapper of its own");
        check(nextReader.enable() == 0, "the new reader reaches the core");
        check(extraSub.delete_contained_entities() == 0, "second delete_contained_entities() rc == 0");
        check(dpReader.delete_subscriber(extraSub) == 0, "delete_subscriber(extraSub) rc == 0");
        System.out.println("  deleted entities' wrappers are retired: OK");

        System.out.println("All Java binding smoke checks passed.");
    }
}
