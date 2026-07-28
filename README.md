# SMS balance enquiry with `ramith/smpp`

An end-to-end example of the [`ramith/smpp`](https://central.ballerina.io/ramith/smpp/1.0.1)
Ballerina connector: a **self-service short code** for a Namibian mobile operator.

A subscriber texts `BAL` to short code **1200**. The Ballerina service binds to the
operator's SMSC over SMPP v3.4, receives the message, calls the operator's **billing
REST API**, and composes the reply SMS:

```
+264811234567 --"BAL"--> [ SMSC ] --deliver_sm--> [ Ballerina short code ] --POST /billing/balance--> [ billing API ]
                                                            |                                              |
                                                            +<------------- balance JSON ------------------+
                                                            v
                              "MTC: Airtime N$47.50. 1.5 GB data, 12 SMS left, valid to 2026-08-11."
```

A bundled **mock SMSC** plays the carrier side and a **stand-in billing API** plays the
back end, so the whole thing runs on your laptop with no carrier account and nothing to
sign up for.

## Prerequisites

- **Ballerina** Swan Lake 2201.13.x — check with `bal version`
- **Java 17+** — only to run the mock SMSC

## Run it

```bash
./run.sh
```

That starts the mock SMSC, waits for it to listen, then starts the service. `Ctrl-C`
stops both.

To watch both sides separately, use two terminals instead:

```bash
# terminal 1 — the carrier side
cd mock-smsc && ./gradlew run --args="steady 2775"

# terminal 2 — the short code + billing API
cd balance_enquiry && bal run
```

Every 3 seconds the mock SMSC pushes the next message in its scripted stream, so within
20 seconds you see every branch of the flow:

```
level=INFO message="balance enquiry received" requestId="98c2a594-…" subscriber="+264811234567" keyword="BAL"
level=INFO message="billing API: balance lookup" requestId="98c2a594-…" msisdn="+264811234567" channel="SMS"
level=INFO message="reply SMS ready to send" to="+264811234567" length=87 text="MTC: Airtime N$47.50. 1.5 GB data, 12 SMS left, valid to 2026-08-11. Recharge at *131#."
level=INFO message="reply SMS ready to send" to="+264812345678" length=85 text="MTC: Postpaid balance N$612.35 due 2026-08-31. 20 GB data, 250 SMS left this cycle."
level=INFO message="reply SMS ready to send" to="+264814567890" length=84 text="MTC: Airtime N$3.20. 85 MB data, 0 SMS left, valid to 2026-08-02. Recharge at *131#."
level=WARN message="billing API rejected the enquiry" subscriber="+264855551234" status=404 body={"msisdn":"+264855551234","message":"no billing account for +264855551234"}
level=INFO message="reply SMS ready to send" to="+264855551234" length=83 text="MTC: we could not find an account for this number. Please contact support on 12100."
level=INFO message="ignoring unrecognised keyword" keyword="HELP" subscriber="+264811234567"
level=INFO message="reply delivery receipt" subscriber="+264811234567" status="DELIVRD" messageId="0123456789"
```

## Layout

| Folder | What it is |
|--------|------------|
| [balance_enquiry/](balance_enquiry/) | The example — a Ballerina service package. The SMPP listener lives in [sms_listener.bal](balance_enquiry/sms_listener.bal), the stand-in billing API in [billing_api.bal](balance_enquiry/billing_api.bal), the payload contract in [types.bal](balance_enquiry/types.bal). |
| [mock-smsc/](mock-smsc/) | A small [jsmpp](https://jsmpp.org/)-based mock SMSC (a standalone Gradle app) that plays the carrier. See [its README](mock-smsc/README.md). |

## The scripted enquiry stream

The mock SMSC rotates through these, one every 3 seconds, so every code path in the
example is exercised on each cycle:

| Inbound SMS | Subscriber | What it demonstrates |
|-------------|------------|----------------------|
| `BAL` | `+264811234567` (MTC prepaid) | The happy path: airtime, data and SMS balances in the reply. |
| `BALANCE` | `+264812345678` (MTC postpaid) | The same flow, replied to with postpaid wording. |
| `saldo` | `+264814567890` (MTC prepaid) | Keyword normalisation — `saldo` is the Afrikaans term, and case is irrelevant. |
| `BAL` | `+264855551234` (TN Mobile) | The billing API returns **404**. A *permanent* failure: reply with an apology, and acknowledge the message. |
| `HELP` | `+264811234567` | A keyword this short code does not own — ignored without calling the API. |
| *(delivery receipt)* | — | A DLR for a reply sent earlier, correlated by `messageId`. |

## Sample payloads

**Request** — `POST {billingApiUrl}/balance`, one per recognised enquiry:

```json
{
  "requestId": "98c2a594-b2a1-4228-bb20-651e0ab66399",
  "msisdn": "+264811234567",
  "shortCode": "1200",
  "keyword": "BAL",
  "text": "BAL",
  "channel": "SMS",
  "receivedAt": "2026-07-28T15:44:48.609Z"
}
```

SMPP delivers an international address without the leading `+` (the type-of-number field
carries that meaning), so the service normalises `264811234567` to E.164 before calling
the API. `requestId` is what you correlate on across the SMSC, this service, and billing.

**Response — 200**, subscriber resolved:

```json
{
  "msisdn": "+264811234567",
  "accountType": "PREPAID",
  "currency": "NAD",
  "airtimeBalance": 47.50,
  "dataBalanceMb": 1536,
  "smsBalance": 12,
  "bundleExpiry": "2026-08-11"
}
```

**Response — 404**, no account for that MSISDN:

```json
{
  "msisdn": "+264855551234",
  "message": "no billing account for +264855551234"
}
```

While the example is running you can call the billing API directly:

```bash
curl -s http://localhost:8080/billing/balance \
  -H 'Content-Type: application/json' \
  -d '{"requestId":"demo-1","msisdn":"+264811234567","shortCode":"1200","keyword":"BAL","text":"BAL","receivedAt":"2026-07-28T15:44:48Z"}'
```

## How failures are handled

The listener runs in the connector's default `smpp:SYNC` response mode, which means the
value `onDeliverSm` returns decides the `deliver_sm_resp`. The example uses that
deliberately:

- **Billing API returns 4xx** — it understood the request and said no. Redelivery would
  produce the same answer forever, so the message is acknowledged and the subscriber gets
  an apology SMS.
- **Billing API unreachable, timing out, or 5xx** — transient. The handler returns the
  error, which NACKs the `deliver_sm` (`ESME_RX_T_APPN`); most SMSCs then redeliver, so a
  brief billing outage does not lose subscriber enquiries. To see it, point
  `billingApiUrl` at a dead port and watch the mock SMSC resend.
- **SMSC session drops** — the connector's default `rebindPolicy` reconnects with
  exponential backoff, and `onError` logs each attempt. Run the mock SMSC with
  `--args="flaky 2775"` to watch it happen.

## Against a real SMSC and a real billing API

Every connection setting is `configurable`. Create `balance_enquiry/Config.toml`:

```toml
host = "smsc.example.com.na"
port = 2775
systemId = "your-system-id"
password = "your-password"
billingApiUrl = "https://billing.internal.example/api/v1"
senderName = "MTC"
```

…or pass them on the command line: `bal run -- -Chost=… -Cport=…`.

Keep the real bind password out of the repo — put it in a separate file and point
`BAL_CONFIG_FILES` at it (`Config.toml` is already gitignored here):

```bash
BAL_CONFIG_FILES=/etc/short-code/secrets.toml bal run
```

To use your own billing API, delete [billing_api.bal](balance_enquiry/billing_api.bal) and
set `billingApiUrl`. The only contract that matters is the one in
[types.bal](balance_enquiry/types.bal).

## A note on sending

`ramith/smpp` is a **receive-only trigger** — it binds as an SMPP receiver/transceiver and
dispatches inbound PDUs, but has no `submit_sm`/transmit API. So the example composes the
reply SMS and logs it rather than sending it. In production, `reply()` in
[sms_listener.bal](balance_enquiry/sms_listener.bal) is where you would hand the text to
your sending path — an SMS gateway REST API, a transmitter session, or a queue that a
sender drains.
