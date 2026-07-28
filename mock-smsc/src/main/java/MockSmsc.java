// A configurable jsmpp-based mock SMSC for the ramith/smpp balance-enquiry example.
//
// This is NOT a real SMSC. It accepts any bind (receiver or transceiver) and then
// pushes a scripted stream of inbound PDUs at the bound client, so the example can
// be exercised end to end with `bal run` and no carrier account.
//
// The scripted stream models a Namibian prepaid/postpaid self-service short code:
// subscribers on +264 81 (MTC) and +264 85 (TN Mobile) text a balance keyword to
// short code 1200, and the SMSC also pushes a delivery receipt for an earlier reply.
//
// Usage:  ./gradlew run --args="<scenario> [port]"
//   steady (default) — accept the bind and forever rotate through the enquiry stream.
//   flaky            — accept, push a few enquiries, then hard-drop the link so the
//                      client's rebind/backoff logic kicks in; then re-accept.
import org.jsmpp.bean.*;
import org.jsmpp.extra.ProcessRequestException;
import org.jsmpp.session.*;

import java.nio.charset.StandardCharsets;

public class MockSmsc {

    private static final long PUSH_INTERVAL_MS = 3000L;

    /** The self-service short code subscribers text their balance enquiry to. */
    private static final String SHORT_CODE = "1200";

    // A well-formed SMPP v3.4 Appendix-B receipt body — the exact shape jsmpp's
    // receipt parser accepts, so the connector surfaces a populated `sms.receipt`.
    private static final String RECEIPT_BODY =
            "id:0123456789 sub:001 dlvrd:001 submit date:2607281130 "
            + "done date:2607281131 stat:DELIVRD err:000 text:MTC: Airtime N$";

    /** One scripted mobile-originated enquiry: who texted, what they texted, and why. */
    private record Enquiry(String msisdn, String text, String note) {}

    // The rotation deliberately covers every branch the example has to handle: the happy
    // paths (prepaid/postpaid, English and Afrikaans keywords), a subscriber the billing
    // API has no account for (HTTP 404 — a *permanent* failure), and a keyword this short
    // code does not own (never reaches the API at all).
    private static final Enquiry[] STREAM = {
            new Enquiry("264811234567", "BAL", "MTC prepaid subscriber"),
            new Enquiry("264812345678", "BALANCE", "MTC postpaid subscriber"),
            new Enquiry("264814567890", "saldo", "Afrikaans keyword, lower case"),
            new Enquiry("264855551234", "BAL", "TN Mobile number with no billing account"),
            new Enquiry("264811234567", "HELP", "keyword this short code does not own"),
    };

    public static void main(String[] args) throws Exception {
        String scenario = args.length > 0 ? args[0].toLowerCase() : "steady";
        int port = args.length > 1 ? Integer.parseInt(args[1]) : 2775;

        SMPPServerSessionListener listener = new SMPPServerSessionListener(port);
        System.out.println("[mock-smsc] scenario=" + scenario + " listening on port " + port
                + " (short code " + SHORT_CODE + ")");

        // Accept binds forever: when one client disconnects we simply loop back to
        // accept() and wait for the next bind, so restarting the example just works.
        while (true) {
            SMPPServerSession session = listener.accept();
            System.out.println("[mock-smsc] TCP connection accepted");
            session.setMessageReceiverListener(new NoOpListener());
            try {
                BindRequest bind = session.waitForBind(15_000);
                System.out.println("[mock-smsc] BIND accepted (systemId=" + bind.getSystemId() + ")");
                bind.accept("mock-smsc");
                serve(session, scenario);
            } catch (Exception e) {
                System.out.println("[mock-smsc] session ended: " + e.getClass().getSimpleName()
                        + (e.getMessage() != null ? " - " + e.getMessage() : ""));
            } finally {
                session.unbindAndClose();
            }
        }
    }

    private static void serve(SMPPServerSession session, String scenario) throws Exception {
        if (scenario.equals("flaky")) {
            for (int i = 0; i < 3; i++) {
                pushEnquiry(session, STREAM[i]);
                Thread.sleep(PUSH_INTERVAL_MS);
            }
            System.out.println("[mock-smsc] FLAKY: dropping the connection to trigger a rebind");
            session.close(); // hard close, no unbind — looks like a network drop to the client
            return;
        }
        // steady: rotate through the enquiry stream, then a delivery receipt, forever.
        int i = 0;
        while (true) {
            int step = i % (STREAM.length + 1);
            if (step == STREAM.length) {
                pushReceipt(session);
            } else {
                pushEnquiry(session, STREAM[step]);
            }
            i++;
            Thread.sleep(PUSH_INTERVAL_MS);
        }
    }

    /** A mobile-originated balance enquiry from a subscriber MSISDN to the short code. */
    private static void pushEnquiry(SMPPServerSession s, Enquiry e) throws Exception {
        deliver(s, e.msisdn(), SHORT_CODE, new ESMClass(),
                new GeneralDataCoding(Alphabet.ALPHA_DEFAULT),
                e.text().getBytes(StandardCharsets.US_ASCII));
        System.out.println("[mock-smsc] -> MO '" + e.text() + "' from +" + e.msisdn()
                + "  (" + e.note() + ")");
    }

    /** A deliver_sm flagged as an SMSC delivery receipt (the esm_class receipt bit). */
    private static void pushReceipt(SMPPServerSession s) throws Exception {
        deliver(s, SHORT_CODE, "264811234567",
                new ESMClass(DeliverSm.composeSmscDeliveryReceipt((byte) 0)),
                new RawDataCoding((byte) 0),
                RECEIPT_BODY.getBytes(StandardCharsets.US_ASCII));
        System.out.println("[mock-smsc] -> delivery receipt for an earlier reply (stat:DELIVRD)");
    }

    private static void deliver(SMPPServerSession s, String src, String dst,
            ESMClass esm, DataCoding dcs, byte[] body) throws Exception {
        s.deliverShortMessage(
                "", TypeOfNumber.INTERNATIONAL, NumberingPlanIndicator.ISDN, src,
                TypeOfNumber.INTERNATIONAL, NumberingPlanIndicator.ISDN, dst,
                esm, (byte) 0, (byte) 0,
                new RegisteredDelivery(0), dcs, body);
    }

    /** No-op server listener: this example only receives, so nothing here is exercised. */
    static class NoOpListener implements ServerMessageReceiverListener {
        public SubmitSmResult onAcceptSubmitSm(SubmitSm s, SMPPServerSession src) throws ProcessRequestException { return null; }
        public SubmitMultiResult onAcceptSubmitMulti(SubmitMulti s, SMPPServerSession src) throws ProcessRequestException { return null; }
        public QuerySmResult onAcceptQuerySm(QuerySm s, SMPPServerSession src) throws ProcessRequestException { return null; }
        public void onAcceptReplaceSm(ReplaceSm s, SMPPServerSession src) throws ProcessRequestException { }
        public void onAcceptCancelSm(CancelSm s, SMPPServerSession src) throws ProcessRequestException { }
        public BroadcastSmResult onAcceptBroadcastSm(BroadcastSm s, SMPPServerSession src) throws ProcessRequestException { return null; }
        public void onAcceptCancelBroadcastSm(CancelBroadcastSm s, SMPPServerSession src) throws ProcessRequestException { }
        public QueryBroadcastSmResult onAcceptQueryBroadcastSm(QueryBroadcastSm s, SMPPServerSession src) throws ProcessRequestException { return null; }
        public DataSmResult onAcceptDataSm(DataSm d, Session src) throws ProcessRequestException { return null; }
    }
}
