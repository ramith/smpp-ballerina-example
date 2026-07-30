// balance_enquiry — an SMS self-service short code for a Namibian mobile operator.
//
// A subscriber texts BAL (or BALANCE / SALDO) to short code 1200. This service binds
// to the operator's SMSC over SMPP, and for every inbound enquiry calls the operator's
// billing REST API, composes the reply SMS, and sends it straight back to the handset.
//
// The reply goes back out over the SAME SMPP session the enquiry arrived on: the
// service declares an `smpp:Caller` parameter and calls `caller->submit(...)`. That
// needs a TRANSCEIVER bind (a RECEIVER bind cannot transmit) and `ramith/smpp` 1.1.0
// or newer.
import ballerina/http;
import ballerina/log;
import ballerina/time;
import ballerina/uuid;

import ramith/smpp;

// SMSC connection settings. The defaults match the bundled mock SMSC, so this example
// runs as-is against `mock-smsc$ ./gradlew run --args="steady 2775"`. Override them with
// a Config.toml or `bal run -- -Chost=... -Cport=...` to point at a real SMSC.
configurable string host = "localhost";
configurable int port = 2775;
configurable string systemId = "esme";
configurable string password = "password";

// The billing REST API this short code queries. It defaults to the stand-in service in
// `billing_api.bal`, which starts alongside this listener so the example needs nothing
// external. Point it at your own API and delete that file.
configurable string billingApiUrl = "http://localhost:8080/billing";

// Brand the reply SMS is sent under — subscribers see this in the message body.
configurable string senderName = "MTC";

// The short code replies are sent FROM, so the subscriber's handset shows 1200 rather
// than a bare number — and a reply to that thread comes back to this same service.
configurable string shortCode = "1200";

// Keywords this short code answers a balance enquiry for. `SALDO` is the Afrikaans
// (and Portuguese) term, widely used across southern Africa alongside English.
final readonly & string[] balanceKeywords = ["BAL", "BALANCE", "SALDO"];

// N$ is the local symbol for the Namibian dollar; the South African rand circulates at
// par in Namibia, so it is worth rendering too. Anything else falls back to its ISO code.
final readonly & map<string> currencySymbols = {"NAD": "N$", "ZAR": "R"};

// A single-part GSM-7 SMS holds 160 characters; past that the operator pays for two.
// The connector itself does not split: it rejects a body over 254 octets outright
// (see "Known limitations" in the connector docs), so staying inside one part is the
// short code's job, and every reply this service composes does.
const SINGLE_SMS_LENGTH = 160;

// The billing call happens INSIDE the deliver_sm handler (see `responseMode` below), so
// its timeout is part of how long the SMSC waits for the ack. Keep it well under the
// SMSC's own transaction timer.
final http:Client billingApi = check new (billingApiUrl, {timeout: 5});

listener smpp:Listener smscListener = check new ({
    host,
    port,
    systemId,
    password,
    // TRANSCEIVER, not RECEIVER: this short code replies on the same session, and only
    // a transceiver bind may transmit. On a RECEIVER bind `caller->submit` fails fast
    // with an error naming this field.
    bindType: smpp:TRANSCEIVER,
    // Applied to every reply that does not set its own `sourceAddr`.
    sourceAddr: {value: shortCode}
});

service on smscListener {

    // Invoked for every inbound deliver_sm. The second parameter is what makes this
    // short code two-way: the connector hands the service an `smpp:Caller` bound to
    // this same session, so the reply needs no second connection and no gateway. It is
    // matched by TYPE, not position, and declaring it is opt-in.
    //
    // The listener defaults to `smpp:SYNC`, which means the value returned here decides
    // the deliver_sm_resp: returning `()` acknowledges the message, and returning an
    // error NACKs it (ESME_RX_T_APPN) so the SMSC redelivers. That is exactly the
    // behaviour you want for a billing API that is briefly down — and exactly what you
    // do *not* want for an enquiry that can never succeed, such as an unknown keyword or
    // an MSISDN with no account. Those are answered, logged, and acknowledged.
    //
    // The cost of SYNC is that everything below — the billing call AND the reply — runs
    // before the SMSC gets its ack. If that outlasts the SMSC's transaction timer, the
    // SMSC assumes the enquiry was never handled and redelivers it, and the subscriber
    // gets the same reply twice. That is why `billingApi` carries a short timeout. For a
    // high-volume short code, `responseMode: smpp:ASYNC` acks first and removes the race
    // entirely — at the cost of the free redelivery this service relies on above.
    remote function onDeliverSm(smpp:Sms sms, smpp:Caller caller) returns error? {
        // The SMSC also pushes receipts for replies this short code sent earlier. They
        // are not enquiries — record the outcome and move on.
        if sms.deliveryReceipt {
            // Correlate on `receiptedMessageId` — the receipted_message_id TLV. It is
            // the only key SMPP guarantees, and it holds exactly the id `submit`
            // returned for the reply. `receipt.id`, parsed out of the human-readable
            // body, is best-effort and SMSCs format it inconsistently; keep it for
            // display, not for matching. A production short code would look this id up
            // against the ids it stored at submit time.
            log:printInfo("reply delivery receipt",
                    subscriber = toE164(sms.destAddr),
                    status = sms.receipt?.finalStatus,
                    messageId = sms.receiptedMessageId);
            return;
        }

        string keyword = keywordOf(sms.shortMessage);
        if balanceKeywords.indexOf(keyword) is () {
            // Not ours to answer. Real short codes are shared between campaigns, so an
            // unrecognised keyword is routine, not an error.
            log:printInfo("ignoring unrecognised keyword",
                    keyword = keyword, subscriber = toE164(sms.sourceAddr));
            return;
        }

        BalanceEnquiry enquiry = {
            requestId: uuid:createType4AsString(),
            msisdn: toE164(sms.sourceAddr),
            shortCode: sms.destAddr,
            keyword,
            text: sms.shortMessage,
            receivedAt: time:utcToString(time:utcNow())
        };
        log:printInfo("balance enquiry received",
                requestId = enquiry.requestId, subscriber = enquiry.msisdn, keyword = keyword);

        BalanceResponse|error balance = billingApi->/balance.post(enquiry);

        if balance is BalanceResponse {
            reply(enquiry, caller, composeBalanceSms(balance));
            return;
        }

        if balance is http:ClientRequestError {
            // 4xx — the billing API understood us and said no (unknown MSISDN, barred
            // account, ...). Redelivering would produce the same answer forever, so
            // acknowledge the message and tell the subscriber something useful.
            log:printWarn("billing API rejected the enquiry",
                    requestId = enquiry.requestId, subscriber = enquiry.msisdn,
                    status = balance.detail().statusCode, body = balance.detail().body);
            reply(enquiry, caller, accountNotFoundSms());
            return;
        }

        // Anything else — connection refused, timeout, 5xx — is transient. Returning the
        // error NACKs the deliver_sm so the SMSC redelivers it, rather than silently
        // dropping a subscriber's enquiry.
        log:printError("billing API unavailable, NACKing for redelivery", balance,
                requestId = enquiry.requestId, subscriber = enquiry.msisdn);
        return balance;
    }

    // Notified when the SMSC session drops unexpectedly, and again for each failed
    // rebind attempt. The listener's default rebindPolicy already retries with backoff,
    // so this is for visibility — alerting, a connection-health gauge, and so on.
    remote function onError(smpp:Error err) returns error? {
        log:printError("SMSC session error", err, smsc = string `${host}:${port}`);
    }
}

# Sends the composed reply back over the same SMSC session the enquiry arrived on.
#
# A failed reply is deliberately NOT propagated to the caller: the enquiry itself was
# handled, and NACKing it would make the SMSC redeliver the enquiry — asking the billing
# API the same question again to produce the same answer. Retrying the *send* is a
# different decision from retrying the *enquiry*, and `ErrorDetail.possiblySubmitted`
# is what tells you whether a retry is even safe.
#
# + enquiry - the enquiry being answered, for correlation
# + caller - the session-bound sender the connector handed the handler
# + text - the reply SMS body
isolated function reply(BalanceEnquiry enquiry, smpp:Caller caller, string text) {
    int length = text.length();
    if length > SINGLE_SMS_LENGTH {
        // Everything this service composes fits, so this is a guard against a future
        // edit. Past 254 octets the connector rejects the submit outright rather than
        // splitting it, so an over-long reply is a bug to catch here, not at the SMSC.
        log:printWarn("reply exceeds a single SMS part",
                requestId = enquiry.requestId, length = length);
    }

    smpp:SubmitResult|smpp:Error sent = caller->submit({
        // Back to wire form: the `+` belongs to E.164 for the REST API, not to SMPP,
        // where type-of-number already says "international". Leaving it on sends a
        // literal '+' the SMSC has to route around.
        destAddr: toSmppAddress(enquiry.msisdn),
        shortMessage: text,
        // Ask the SMSC to report the outcome. The receipt comes back at `onDeliverSm`
        // with `deliveryReceipt` true, carrying the message id returned below.
        registeredDelivery: smpp:ON_SUCCESS_OR_FAILURE
    });

    if sent is smpp:SubmitResult {
        log:printInfo("reply sent", requestId = enquiry.requestId, to = enquiry.msisdn,
                messageId = sent.messageId, length = length, text = text);
        return;
    }

    // The failure taxonomy is the point of branching here rather than just logging an
    // error: `possiblySubmitted` says whether a retry could duplicate the SMS, and
    // LINK_ABANDONED means retrying this listener is futile no matter how long you wait.
    smpp:ErrorDetail detail = sent.detail();
    if detail.failureMode == smpp:LINK_ABANDONED {
        log:printError("reply not sent and this listener will not recover", sent,
                requestId = enquiry.requestId, to = enquiry.msisdn);
        return;
    }
    log:printError("reply not sent", sent,
            requestId = enquiry.requestId, to = enquiry.msisdn,
            failureMode = detail.failureMode,
            safeToRetry = detail.possiblySubmitted == false);
}

# Composes the reply SMS for a resolved account. Prepaid subscribers are told what
# credit they have left; postpaid subscribers what they owe this cycle.
#
# + balance - the billing API's answer
# + return - the SMS body, worded for the account type
isolated function composeBalanceSms(BalanceResponse balance) returns string {
    string airtime = string `${symbolFor(balance.currency)}${formatAmount(balance.airtimeBalance)}`;
    string allowance = string `${formatData(balance.dataBalanceMb)} data, ${balance.smsBalance} SMS`;
    if balance.accountType == PREPAID {
        string validity = string `valid to ${balance.bundleExpiry}`;
        return string `${senderName}: Airtime ${airtime}. ${allowance} left, ${validity}. Recharge at *131#.`;
    }
    string due = string `${airtime} due ${balance.bundleExpiry}`;
    return string `${senderName}: Postpaid balance ${due}. ${allowance} left this cycle.`;
}

# Composes the reply for a subscriber the billing API has no account for.
#
# + return - the apology SMS body
isolated function accountNotFoundSms() returns string =>
    string `${senderName}: we could not find an account for this number. Please contact support on 12100.`;

# Extracts the keyword from an inbound message: the first word, upper-cased, so
# `bal`, `BAL` and `Bal 2` all resolve to `BAL`.
#
# + text - the raw message body
# + return - the normalised keyword
isolated function keywordOf(string text) returns string {
    string trimmed = text.trim();
    int? space = trimmed.indexOf(" ");
    string first = space is int ? trimmed.substring(0, space) : trimmed;
    return first.toUpperAscii();
}

# Normalises an SMPP address to E.164. The SMSC delivers international addresses
# without the leading `+` (the type-of-number field carries that meaning), while REST
# APIs and CRMs almost always want it.
#
# + addr - the address as it arrived on the PDU
# + return - the address in `+264...` form
isolated function toE164(string addr) returns string =>
    addr.startsWith("+") ? addr : string `+${addr}`;

# The inverse of `toE164`, for addresses going back out over SMPP. International SMPP
# addresses are carried WITHOUT the leading `+` — the type-of-number field is what marks
# them international — so a `+` here would travel as a literal character in the
# destination address.
#
# + e164 - the address in `+264...` form
# + return - the address as SMPP carries it
isolated function toSmppAddress(string e164) returns string =>
    e164.startsWith("+") ? e164.substring(1) : e164;

# Renders a monetary amount with exactly two decimal places, so a balance never
# reads as `N$47.5`.
#
# + amount - the amount to render
# + return - the amount as a fixed two-decimal string
isolated function formatAmount(decimal amount) returns string {
    string rendered = amount.round(2).toString();
    int? dot = rendered.indexOf(".");
    if dot is () {
        return string `${rendered}.00`;
    }
    // One digit after the point — pad it, so `47.5` becomes `47.50`.
    return rendered.length() - dot == 2 ? string `${rendered}0` : rendered;
}

# Renders a data allowance the way a subscriber reads it — megabytes below 1 GB,
# gigabytes to one decimal place above.
#
# + megabytes - the remaining allowance in MB
# + return - a human-readable allowance
isolated function formatData(int megabytes) returns string {
    if megabytes < 1024 {
        return string `${megabytes} MB`;
    }
    // A whole number of gigabytes reads better without the `.0`.
    if megabytes % 1024 == 0 {
        return string `${megabytes / 1024} GB`;
    }
    return string `${(<decimal>megabytes / 1024d).round(1)} GB`;
}

# Maps a currency to the symbol subscribers recognise, falling back to the ISO code.
#
# + currency - the currency the balance is held in
# + return - the local symbol, or the ISO code followed by a space
isolated function symbolFor(Currency currency) returns string =>
    currencySymbols[currency] ?: string `${currency} `;
