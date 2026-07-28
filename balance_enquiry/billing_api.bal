// A stand-in for the operator's billing REST API, so the example runs with nothing
// external. It starts alongside the SMPP listener on `bal run`.
//
// TO POINT AT YOUR OWN API: delete this file and set `billingApiUrl` in Config.toml.
// The only contract that matters is the one in `types.bal` — POST a `BalanceEnquiry`
// to `{billingApiUrl}/balance`, get a `BalanceResponse` back, or a 404 for an MSISDN
// with no account.
import ballerina/http;
import ballerina/log;

configurable int billingApiPort = 8080;

// A handful of Namibian subscribers, standing in for the billing database. Prefixes
// follow the local numbering plan: +264 81 is MTC, +264 85 is TN Mobile.
//
// +264855551234 is deliberately absent — the mock SMSC sends an enquiry from it so the
// 404 path is exercised on every run.
final readonly & map<BalanceResponse> accounts = {
    "+264811234567": {
        msisdn: "+264811234567",
        accountType: PREPAID,
        airtimeBalance: 47.50,
        dataBalanceMb: 1536,
        smsBalance: 12,
        bundleExpiry: "2026-08-11"
    },
    "+264812345678": {
        msisdn: "+264812345678",
        accountType: POSTPAID,
        airtimeBalance: 612.35,
        dataBalanceMb: 20480,
        smsBalance: 250,
        bundleExpiry: "2026-08-31"
    },
    "+264814567890": {
        msisdn: "+264814567890",
        accountType: PREPAID,
        airtimeBalance: 3.20,
        dataBalanceMb: 85,
        smsBalance: 0,
        bundleExpiry: "2026-08-02"
    }
};

service /billing on new http:Listener(billingApiPort) {

    # Resolves a subscriber's balance.
    #
    # + enquiry - the enquiry raised by the SMS short code
    # + return - the subscriber's balances, or `404` if the MSISDN has no account
    resource function post balance(BalanceEnquiry enquiry) returns BalanceResponse|http:NotFound {
        log:printInfo("billing API: balance lookup",
                requestId = enquiry.requestId, msisdn = enquiry.msisdn, channel = enquiry.channel);

        BalanceResponse? account = accounts[enquiry.msisdn];
        if account is () {
            SubscriberNotFound notFound = {
                msisdn: enquiry.msisdn,
                message: string `no billing account for ${enquiry.msisdn}`
            };
            http:NotFound response = {body: notFound};
            return response;
        }
        return account;
    }
}
