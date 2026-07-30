// A configurable jsmpp-based mock SMSC for the ramith/smpp balance-enquiry example.
//
// This is NOT a real SMSC. It accepts any bind (receiver or transceiver) and then
// pushes a scripted stream of inbound PDUs at the bound client, so the example can
// be exercised end to end with `bal run` and no carrier account.
//
// The scripted stream models a Namibian prepaid/postpaid self-service short code:
// subscribers on +264 81 (MTC) and +264 85 (TN Mobile) text a balance keyword to
// short code 1200. Since ramith/smpp 1.1.x the example REPLIES over the same session,
// so this mock also plays the carrier's send side: it accepts each `submit_sm`, mints
// a message id the way a real SMSC does, and — when the reply asked for one — pushes
// back a delivery receipt carrying that id, so the whole round trip is visible.
//
// Usage:  ./gradlew run --args="<scenario> [port]"
//   steady (default) — accept the bind and forever rotate through the enquiry stream.
//   flaky            — accept, push a few enquiries, then hard-drop the link so the
//                      client's rebind/backoff logic kicks in; then re-accept.
import org.jsmpp.bean.*;
import org.jsmpp.extra.ProcessRequestException;
import org.jsmpp.session.*;
import org.jsmpp.util.MessageId;

import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicLong;

public class MockSmsc {

    private static final long PUSH_INTERVAL_MS = 3000L;

    /** The self-service short code subscribers text their balance enquiry to. */
    private static final String SHORT_CODE = "1200";

    /** Message ids handed back on submit_sm_resp, as a real SMSC would allocate them. */
    private static final AtomicLong NEXT_MESSAGE_ID = new AtomicLong(1000);

    /**
     * The session currently bound, so the submit handler can push a delivery receipt
     * back down the same link. One client at a time is all this mock serves.
     */
    private static volatile SMPPServerSession boundSession;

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
            session.setMessageReceiverListener(new ReplyAcceptingListener());
            boundSession = session;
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
        // steady: rotate through the enquiry stream forever. Delivery receipts are no
        // longer scripted here — they are pushed in response to the replies the example
        // actually submits, so the receipt the client sees always belongs to a message
        // it really sent.
        int i = 0;
        while (true) {
            pushEnquiry(session, STREAM[i % STREAM.length]);
            i++;
            Thread.sleep(PUSH_INTERVAL_MS);
        }
    }

    /**
     * A mobile-originated balance enquiry from a subscriber MSISDN to the short code.
     *
     * <p>Logged BEFORE the send, deliberately. `deliverShortMessage` blocks until the
     * deliver_sm_resp arrives, and in the client's default SYNC response mode that resp
     * is only sent once its handler has finished — which now includes submitting the
     * reply. Logging afterwards would therefore print the enquiry *after* the reply it
     * caused, which is true to the wire but reads backwards.
     */
    private static void pushEnquiry(SMPPServerSession s, Enquiry e) throws Exception {
        System.out.println("[mock-smsc] -> MO       '" + e.text() + "' from +" + e.msisdn()
                + "  (" + e.note() + ")");
        deliver(s, e.msisdn(), SHORT_CODE, new ESMClass(),
                new GeneralDataCoding(Alphabet.ALPHA_DEFAULT),
                e.text().getBytes(StandardCharsets.US_ASCII));
    }

    /**
     * A deliver_sm flagged as an SMSC delivery receipt for a reply this mock accepted.
     *
     * <p>Two things make it a useful teaching fixture rather than a prop. The body is a
     * well-formed Appendix-B receipt, so jsmpp's parser populates `sms.receipt`. And it
     * also carries the <b>receipted_message_id TLV</b> (0x001E) holding the id this mock
     * returned on the submit_sm_resp — that TLV is the only correlation key SMPP
     * guarantees, and it is what the example matches on. The `id:` inside the body is
     * the same value here, but a real SMSC is free to format that field differently,
     * which is exactly why the TLV exists.
     */
    private static void pushReceipt(SMPPServerSession s, String messageId, String msisdn,
            String replyText) throws Exception {
        String stamp = java.time.format.DateTimeFormatter.ofPattern("yyMMddHHmm")
                .format(java.time.LocalDateTime.now());
        String echo = replyText.length() > 20 ? replyText.substring(0, 20) : replyText;
        String body = "id:" + messageId + " sub:001 dlvrd:001 submit date:" + stamp
                + " done date:" + stamp + " stat:DELIVRD err:000 text:" + echo;
        s.deliverShortMessage(
                "", TypeOfNumber.INTERNATIONAL, NumberingPlanIndicator.ISDN, SHORT_CODE,
                TypeOfNumber.INTERNATIONAL, NumberingPlanIndicator.ISDN, msisdn,
                new ESMClass(DeliverSm.composeSmscDeliveryReceipt((byte) 0)), (byte) 0, (byte) 0,
                new RegisteredDelivery(0), new RawDataCoding((byte) 0),
                body.getBytes(StandardCharsets.US_ASCII),
                new OptionalParameter.Receipted_message_id(messageId));
        System.out.println("[mock-smsc] -> DLR      id=" + messageId + " stat:DELIVRD to +" + msisdn);
    }

    private static void deliver(SMPPServerSession s, String src, String dst,
            ESMClass esm, DataCoding dcs, byte[] body) throws Exception {
        s.deliverShortMessage(
                "", TypeOfNumber.INTERNATIONAL, NumberingPlanIndicator.ISDN, src,
                TypeOfNumber.INTERNATIONAL, NumberingPlanIndicator.ISDN, dst,
                esm, (byte) 0, (byte) 0,
                new RegisteredDelivery(0), dcs, body);
    }

    /**
     * The carrier's send side. Since ramith/smpp 1.1.x the example replies on the same
     * session, so `submit_sm` is the one operation here that must behave like a real
     * SMSC: allocate a message id, return it on the submit_sm_resp, and — if the ESME
     * asked for a receipt — deliver one carrying that id.
     *
     * <p>Returning `null` from `onAcceptSubmitSm` (as this class used to) is NOT a
     * benign no-op: jsmpp dereferences the result when writing the response, so the
     * reply would never be answered and every submit would hang to the client's
     * transaction timeout.
     */
    static class ReplyAcceptingListener implements ServerMessageReceiverListener {

        public SubmitSmResult onAcceptSubmitSm(SubmitSm s, SMPPServerSession src)
                throws ProcessRequestException {
            String messageId = Long.toString(NEXT_MESSAGE_ID.getAndIncrement());
            // MessageId's constructor validates against the SMPP field limit; a
            // counter can never breach it, so this cannot fire in practice.
            MessageId id;
            try {
                id = new MessageId(messageId);
            } catch (org.jsmpp.PDUStringException e) {
                throw new ProcessRequestException("bad message id", 0x00000008, e);
            }
            String msisdn = s.getDestAddress();
            String text = new String(s.getShortMessage(), StandardCharsets.ISO_8859_1);
            System.out.println("[mock-smsc] <- REPLY    id=" + messageId + " to +" + msisdn
                    + ": \"" + text + "\"");

            // Deliver the receipt from another thread, after a beat: we are on the
            // session's PDU reader thread here, and pushing a deliver_sm before this
            // method returns would sit in front of the submit_sm_resp the client is
            // still waiting for.
            if (SMSCDeliveryReceipt.SUCCESS_FAILURE.containedIn(s.getRegisteredDelivery())
                    || SMSCDeliveryReceipt.SUCCESS.containedIn(s.getRegisteredDelivery())) {
                SMPPServerSession session = boundSession;
                Thread receipt = new Thread(() -> {
                    try {
                        Thread.sleep(700);
                        if (session != null) {
                            pushReceipt(session, messageId, msisdn, text);
                        }
                    } catch (Exception e) {
                        System.out.println("[mock-smsc] could not deliver receipt for id="
                                + messageId + ": " + e);
                    }
                }, "mock-smsc-dlr-" + messageId);
                receipt.setDaemon(true);
                receipt.start();
            }
            // The String constructors of SubmitSmResult are package-private; MessageId
            // is the public way to build one.
            return new SubmitSmResult(id, new OptionalParameter[0]);
        }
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
