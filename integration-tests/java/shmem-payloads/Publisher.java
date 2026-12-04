// integration-tests/java/shmem-payloads -- publisher. Java port of
// c/shmem-payloads/src/publisher.c -- see that file's header comment for the
// scenario, the frame pattern, the options (-d, -n, --period-ms, -b, --hang)
// and the required stdout markers. Any failure path prints a line starting
// "FAIL:" and exits nonzero.

import io.zzdds.dcps.Dcps;

import java.util.ArrayList;
import java.util.List;

public class Publisher {
    static final int FRAME_BYTES = 256 * 1024;
    static final int MATCH_TIMEOUT_MS = 30000;
    static final int SETTLE_MS = 1000;
    static final int DRAIN_TIMEOUT_MS = 60000;
    static final int HANG_TIMEOUT_MS = 120000;
    static final int POLL_PERIOD_MS = 20;

    private static int writerMatched(Dcps.DDS.DataWriter dw) {
        Dcps.DDS.PublicationMatchedStatus status = new Dcps.DDS.PublicationMatchedStatus();
        return dw.get_publication_matched_status(status) == Dcps.DDS.RETCODE_OK.value ? status.get_current_count() : -1;
    }

    private static void fail(String msg) {
        System.err.println("FAIL: " + msg);
        System.exit(1);
    }

    public static void main(String[] args) throws Exception {
        int domainId = 0, count = 20, periodMs = 20;
        boolean bestEffort = false, hang = false;
        for (int i = 0; i < args.length; i++) {
            if ((args[i].equals("-d") || args[i].equals("--domain")) && i + 1 < args.length) domainId = Integer.parseInt(args[++i]);
            else if (args[i].equals("-n") && i + 1 < args.length) count = Integer.parseInt(args[++i]);
            else if (args[i].equals("--period-ms") && i + 1 < args.length) periodMs = Integer.parseInt(args[++i]);
            else if (args[i].equals("-b")) bestEffort = true;
            else if (args[i].equals("--hang")) hang = true;
        }

        // Frame seq is FRAME_BYTES of this, from seq % 251 on.
        Byte[] pattern = new Byte[FRAME_BYTES + 251];
        for (int i = 0; i < pattern.length; i++) pattern[i] = (byte) (i % 251);

        Dcps.DDS.DomainParticipantFactory factory = io.zzdds.ext.Zzdds.zzdds.DomainParticipantFactory.create();
        if (factory == null) fail("DomainParticipantFactory.create() failed");
        Dcps.DDS.DomainParticipant dp = factory.create_participant(domainId, null, null, 0);
        if (dp == null) fail("create_participant() failed on domain " + domainId);
        if (PayloadFrameTypeSupport.register(dp, "PayloadFrame") != 0) fail("register_type_support failed");
        Dcps.DDS.Topic topic = dp.create_topic("PayloadFrame", "PayloadFrame", null, null, 0);
        if (topic == null) fail("create_topic() failed");
        Dcps.DDS.Publisher pub = dp.create_publisher(null, null, 0);
        if (pub == null) fail("create_publisher() failed");

        Dcps.DDS.DataWriterQos dwQos = new Dcps.DDS.DataWriterQos();
        pub.get_default_datawriter_qos(dwQos);
        dwQos.get_reliability().set_kind(bestEffort
            ? Dcps.DDS.ReliabilityQosPolicyKind.BEST_EFFORT_RELIABILITY_QOS
            : Dcps.DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS);
        dwQos.get_history().set_kind(Dcps.DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS);
        Dcps.DDS.DataWriter dw = pub.create_datawriter(topic, dwQos, null, 0);
        if (dw == null) fail("create_datawriter() failed");
        System.out.println("Create writer for topic: PayloadFrame");
        System.out.flush();
        PayloadFrameDataWriter writer = new PayloadFrameDataWriter(dw);

        long deadline = System.currentTimeMillis() + MATCH_TIMEOUT_MS;
        while (writerMatched(dw) < 1) {
            if (System.currentTimeMillis() > deadline) fail("no reader matched within " + (MATCH_TIMEOUT_MS / 1000) + "s");
            Thread.sleep(POLL_PERIOD_MS);
        }
        Thread.sleep(SETTLE_MS);

        for (int seq = 0; seq < count; seq++) {
            Payload_frame.PayloadFrame frame = new Payload_frame.PayloadFrame();
            frame.set_seq(seq);
            int start = seq % 251;
            List<Byte> data = new ArrayList<>(FRAME_BYTES);
            for (int i = 0; i < FRAME_BYTES; i++) data.add(pattern[start + i]);
            frame.set_data(data);
            if (writer.write(frame, 0L) != Dcps.DDS.RETCODE_OK.value) fail("write() failed at seq=" + seq);
            System.out.println("Publisher: wrote seq=" + seq);
            System.out.flush();
            if (periodMs > 0) Thread.sleep(periodMs);
        }

        if (hang) {
            System.out.println("Publisher: wrote all; waiting to be killed.");
            System.out.flush();
            Thread.sleep(HANG_TIMEOUT_MS);
            fail("not killed within " + (HANG_TIMEOUT_MS / 1000) + "s");
        }

        deadline = System.currentTimeMillis() + DRAIN_TIMEOUT_MS;
        while (writerMatched(dw) != 0) {
            if (System.currentTimeMillis() > deadline) fail("readers did not leave within " + (DRAIN_TIMEOUT_MS / 1000) + "s (matched: " + writerMatched(dw) + ")");
            Thread.sleep(POLL_PERIOD_MS);
        }
        System.out.println("Publisher: done.");
        System.out.flush();
        factory.delete_participant(dp);
    }
}
