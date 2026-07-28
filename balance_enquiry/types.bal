// The contract between the SMPP short code and the billing REST API.

# Whether the subscriber pays before or after use. Drives which figures the reply
# SMS quotes: prepaid subscribers care about airtime credit, postpaid about the
# amount accrued this cycle.
public enum AccountType {
    # Pays up front; the balance is airtime credit remaining.
    PREPAID,
    # Billed at the end of the cycle; the balance is what is owed.
    POSTPAID
}

# The channel an enquiry arrived on. One billing API typically serves all of them;
# only `SMS` is implemented here.
public enum Channel {
    # A short code SMS, as in this example.
    SMS,
    # A USSD session, e.g. `*682#`.
    USSD,
    # The operator's self-care app.
    APP
}

# Currencies this operator bills in (ISO 4217). The South African rand circulates in
# Namibia at par with the Namibian dollar, so both are worth handling.
public enum Currency {
    # Namibian dollar.
    NAD,
    # South African rand.
    ZAR
}

# The payload the short code POSTs to the billing API for every balance enquiry. One
# request per inbound SMS. Closed, because this is the contract the short code
# *produces* — an unexpected field here would be a bug on our side, not tolerance.
public type BalanceEnquiry record {|
    # Correlation id for this enquiry, generated on arrival. What you trace on across
    # the SMSC, this service, and the billing system.
    string requestId;
    # The subscriber, in E.164 form (`+264...`) — SMPP delivers it without the `+`.
    string msisdn;
    # The short code the subscriber texted (the `destAddr` of the `deliver_sm`).
    string shortCode;
    # The normalised keyword that was recognised, e.g. `BAL`.
    string keyword;
    # The raw message text, kept verbatim for audit.
    string text;
    # How the enquiry reached us.
    Channel channel = SMS;
    # When the short code received the enquiry (RFC 3339).
    string receivedAt;
|};

# The billing API's answer for a subscriber that exists. Deliberately **open**: this is
# data arriving from a system we do not own, and a real billing API that adds a field
# must not break the short code (Postel's law).
public type BalanceResponse record {
    # Echo of the subscriber the figures belong to.
    string msisdn;
    # Prepaid or postpaid; the reply SMS is worded differently for each.
    AccountType accountType;
    # Currency of the monetary fields.
    Currency currency = NAD;
    # Prepaid airtime credit, or (postpaid) the balance outstanding this cycle.
    decimal airtimeBalance;
    # Remaining data allowance, in megabytes.
    int dataBalanceMb;
    # Remaining bundled SMS.
    int smsBalance;
    # Date the current bundle lapses (`YYYY-MM-DD`).
    string bundleExpiry;
};

# The billing API's answer for an MSISDN it has no account for — returned with a 404,
# which this example treats as a *permanent* failure (see `sms_listener.bal`).
public type SubscriberNotFound record {|
    # The MSISDN that could not be resolved.
    string msisdn;
    # Human-readable reason, for logs and support tooling.
    string message;
|};
