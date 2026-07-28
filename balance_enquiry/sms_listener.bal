// balance_enquiry — an SMS self-service short code for a Namibian mobile operator.
//
// A subscriber texts BAL (or BALANCE / SALDO) to short code 1200. This service binds
// to the operator's SMSC as an SMPP receiver, and for every inbound enquiry calls the
// operator's billing REST API and composes the reply SMS.
//
// `ramith/smpp` is a receive-only trigger — it has no submit_sm/transmit API — so the
// composed reply is logged rather than sent. In production this is where you would hand
// the text to your sending path (an SMS gateway REST API, a transmitter session, or a
// queue that a sender drains).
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

// Keywords this short code answers a balance enquiry for. `SALDO` is the Afrikaans
// (and Portuguese) term, widely used across southern Africa alongside English.
final readonly & string[] balanceKeywords = ["BAL", "BALANCE", "SALDO"];

// N$ is the local symbol for the Namibian dollar; the South African rand circulates at
// par in Namibia, so it is worth rendering too. Anything else falls back to its ISO code.
final readonly & map<string> currencySymbols = {"NAD": "N$", "ZAR": "R"};

// A single-part GSM-7 SMS holds 160 characters; past that the operator pays for two.
const SINGLE_SMS_LENGTH = 160;

final http:Client billingApi = check new (billingApiUrl);

listener smpp:Listener smscListener = check new ({
    host,
    port,
    systemId,
    password,
    bindType: smpp:RECEIVER
});

service on smscListener {

    // Invoked for every inbound deliver_sm. A RECEIVER bind never sends, so this is the
    // only callback the flow needs; `onError` below just reports session trouble.
    //
    // The listener defaults to `smpp:SYNC`, which means the value returned here decides
    // the deliver_sm_resp: returning `()` acknowledges the message, and returning an
    // error NACKs it (ESME_RX_T_APPN) so the SMSC redelivers. That is exactly the
    // behaviour you want for a billing API that is briefly down — and exactly what you
    // do *not* want for an enquiry that can never succeed, such as an unknown keyword or
    // an MSISDN with no account. Those are answered, logged, and acknowledged.
    remote function onDeliverSm(smpp:Sms sms) returns error? {
        // The SMSC also pushes receipts for replies this short code sent earlier. They
        // are not enquiries — record the outcome and move on.
        if sms.deliveryReceipt {
            log:printInfo("reply delivery receipt",
                    subscriber = toE164(sms.destAddr),
                    status = sms.receipt?.finalStatus,
                    messageId = sms.receipt?.id);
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
            reply(enquiry, composeBalanceSms(balance));
            return;
        }

        if balance is http:ClientRequestError {
            // 4xx — the billing API understood us and said no (unknown MSISDN, barred
            // account, ...). Redelivering would produce the same answer forever, so
            // acknowledge the message and tell the subscriber something useful.
            log:printWarn("billing API rejected the enquiry",
                    requestId = enquiry.requestId, subscriber = enquiry.msisdn,
                    status = balance.detail().statusCode, body = balance.detail().body);
            reply(enquiry, accountNotFoundSms());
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

# Hands a composed reply to the sending path. The connector is receive-only, so this
# logs the message instead of submitting it — swap the body for your gateway call.
#
# + enquiry - the enquiry being answered, for correlation
# + text - the reply SMS body
isolated function reply(BalanceEnquiry enquiry, string text) {
    int length = text.length();
    if length > SINGLE_SMS_LENGTH {
        // Worth knowing: the operator is billed per part, and some handsets reassemble
        // concatenated parts badly.
        log:printWarn("reply exceeds a single SMS and will be sent concatenated",
                requestId = enquiry.requestId, length = length);
    }
    log:printInfo("reply SMS ready to send",
            requestId = enquiry.requestId, to = enquiry.msisdn, length = length, text = text);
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
