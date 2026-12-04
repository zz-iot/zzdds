// integration-tests/java/shmem-payloads -- subscriber. Java port of
// c/shmem-payloads/src/subscriber.c -- see that file's header comment for the
// modes (default, --late, --hold K, --outlive), the frame check and the
// required stdout markers. Any failure path prints a line starting "FAIL:"
// and exits nonzero.

import io.zzdds.dcps.Dcps;

import java.util.List;

public class Subscriber {
    static final int FRAME_BYTES = 256 * 1024;
    static final int LATE_MIN = 10;
    static final int BATCH = 64;
    static final int RECEIVE_TIMEOUT_MS = 60000;
    static final int HOLD_TIMEOUT_MS = 120000;
    static final int POLL_PERIOD_MS = 20;

    private static int readerMatched(Dcps.DDS.DataReader dr) {
        Dcps.DDS.SubscriptionMatchedStatus status = new Dcps.DDS.SubscriptionMatchedStatus();
        return dr.get_subscription_matched_status(status) == Dcps.DDS.RETCODE_OK.value ? status.get_current_count() : -1;
    }

    private static void fail(String msg) {
        System.err.println("FAIL: " + msg);
        System.exit(1);
    }

    static final class Frames {
        final byte[] pattern = new byte[FRAME_BYTES + 251];
        final int count;
        boolean[] seen;
        int seenN = 0;
        int lastSeq = -1;

        Frames(int count) {
            this.count = count;
            this.seen = new boolean[count];
            for (int i = 0; i < pattern.length; i++) pattern[i] = (byte) (i % 251);
        }

        /** Exits unless {@code frame} is its seq's frame, byte for byte. */
        void check(Payload_frame.PayloadFrame frame) {
            int seq = frame.get_seq();
            if (seq < 0 || seq >= count) fail("unexpected seq=" + seq);
            List<Byte> data = frame.get_data();
            if (data.size() != FRAME_BYTES) fail("seq=" + seq + " is " + data.size() + " bytes, not " + FRAME_BYTES);
            int start = seq % 251;
            for (int i = 0; i < FRAME_BYTES; i++) {
                if (data.get(i) != pattern[start + i]) fail("seq=" + seq + " differs at byte " + i);
            }
        }

        void add(int seq) {
            lastSeq = seq;
            if (seen[seq]) return;
            seen[seq] = true;
            seenN++;
            System.out.println("Subscriber: received seq=" + seq + " intact.");
            System.out.flush();
        }

        void reset() {
            seen = new boolean[count];
            seenN = 0;
        }

        /** Checks every frame not yet read (with {@code take}, every frame, taken). */
        void poll(PayloadFrameDataReader reader, boolean take) {
            PayloadFrameDataReader.Sample[] samples = take
                ? reader.take_n(BATCH, Dcps.DDS.ANY_SAMPLE_STATE.value, Dcps.DDS.ANY_VIEW_STATE.value, Dcps.DDS.ANY_INSTANCE_STATE.value)
                : reader.read_n(BATCH, Dcps.DDS.NOT_READ_SAMPLE_STATE.value, Dcps.DDS.ANY_VIEW_STATE.value, Dcps.DDS.ANY_INSTANCE_STATE.value);
            for (PayloadFrameDataReader.Sample s : samples) {
                if (!s.validData) continue;
                check(s.data);
                add(s.data.get_seq());
            }
        }
    }

    public static void main(String[] args) throws Exception {
        int domainId = 0, count = 20, hold = 5;
        boolean bestEffort = false;
        String mode = "normal";
        for (int i = 0; i < args.length; i++) {
            if ((args[i].equals("-d") || args[i].equals("--domain")) && i + 1 < args.length) domainId = Integer.parseInt(args[++i]);
            else if (args[i].equals("-n") && i + 1 < args.length) count = Integer.parseInt(args[++i]);
            else if (args[i].equals("-b")) bestEffort = true;
            else if (args[i].equals("--late")) mode = "late";
            else if (args[i].equals("--hold") && i + 1 < args.length) {
                mode = "hold";
                hold = Integer.parseInt(args[++i]);
            } else if (args[i].equals("--outlive")) mode = "outlive";
        }
        Frames frames = new Frames(count);

        Dcps.DDS.DomainParticipantFactory factory = io.zzdds.ext.Zzdds.zzdds.DomainParticipantFactory.create();
        if (factory == null) fail("DomainParticipantFactory.create() failed");
        Dcps.DDS.DomainParticipant dp = factory.create_participant(domainId, null, null, 0);
        if (dp == null) fail("create_participant() failed on domain " + domainId);
        if (PayloadFrameTypeSupport.register(dp, "PayloadFrame") != 0) fail("register_type_support failed");
        Dcps.DDS.Topic topic = dp.create_topic("PayloadFrame", "PayloadFrame", null, null, 0);
        if (topic == null) fail("create_topic() failed");
        Dcps.DDS.Subscriber sub = dp.create_subscriber(null, null, 0);
        if (sub == null) fail("create_subscriber() failed");

        Dcps.DDS.DataReaderQos drQos = new Dcps.DDS.DataReaderQos();
        sub.get_default_datareader_qos(drQos);
        drQos.get_reliability().set_kind(bestEffort
            ? Dcps.DDS.ReliabilityQosPolicyKind.BEST_EFFORT_RELIABILITY_QOS
            : Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);
        drQos.get_history().set_kind(Dcps.DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS);
        Dcps.DDS.DataReader rawReader = sub.create_datareader(topic, drQos, null, 0);
        if (rawReader == null) fail("create_datareader() failed");
        System.out.println("Create reader for topic: PayloadFrame");
        System.out.println("Subscriber: ready.");
        System.out.flush();
        PayloadFrameDataReader reader = new PayloadFrameDataReader(rawReader);

        int want = mode.equals("late") ? LATE_MIN : mode.equals("hold") ? hold : count;
        boolean take = mode.equals("normal") || mode.equals("late");
        long deadline = System.currentTimeMillis() + RECEIVE_TIMEOUT_MS;
        while (frames.seenN < want || (mode.equals("late") && frames.lastSeq != count - 1)) {
            if (System.currentTimeMillis() > deadline) {
                fail("received " + frames.seenN + "/" + want + " frames within " + (RECEIVE_TIMEOUT_MS / 1000) + "s (matched: " + readerMatched(rawReader) + ")");
            }
            frames.poll(reader, take);
            Thread.sleep(POLL_PERIOD_MS);
        }

        if (mode.equals("hold")) {
            System.out.println("Subscriber: holding " + frames.seenN + " frames.");
            System.out.flush();
            Thread.sleep(HOLD_TIMEOUT_MS);
            fail("not killed within " + (HOLD_TIMEOUT_MS / 1000) + "s");
        }
        if (mode.equals("outlive")) {
            System.out.println("Subscriber: holding " + frames.seenN + " frames.");
            System.out.flush();
            // Its participant's lease expires: unmatched, while this reader
            // still holds its frames in the dead writer's segment.
            deadline = System.currentTimeMillis() + RECEIVE_TIMEOUT_MS;
            while (readerMatched(rawReader) != 0) {
                if (System.currentTimeMillis() > deadline) fail("the writer was still matched after " + (RECEIVE_TIMEOUT_MS / 1000) + "s");
                Thread.sleep(POLL_PERIOD_MS);
            }
            System.out.println("Subscriber: the writer is gone.");
            System.out.flush();
            int held = frames.seenN;
            frames.reset();
            frames.poll(reader, true);
            if (frames.seenN != held) fail("took " + frames.seenN + " of the " + held + " frames held");
            System.out.println("Subscriber: took " + frames.seenN + " frames intact after the writer died.");
            System.out.flush();
        }

        System.out.println("Subscriber: done.");
        System.out.flush();
        factory.delete_participant(dp);
    }
}
