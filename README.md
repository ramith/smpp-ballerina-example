# SMS balance enquiry with `smpp` protocol

An end-to-end example of the [`smpp`](https://central.ballerina.io/ramith/smpp/1.1.1)
Ballerina connector: a **self-service short code** for a Namibian mobile operator.

## The scenario

A Namibian mobile operator runs a **self-service short code** for its prepaid
subscribers. Someone texts `BAL` to **1200** and gets their airtime, data and SMS
balances back within seconds. `BALANCE` and `SALDO` (Afrikaans) work too.

This Ballerina service is the operator's side of that. It connects to the operator's own
**SMSC** — the network element that carries every SMS — as an **ESME** over SMPP,
receives each enquiry, looks the subscriber up in the **billing system** over REST, and
texts the answer back on the same connection.

## How it works

The reply goes back over the same SMPP session the enquiry arrived on — no gateway, no
second connection:

```
                          (1) deliver_sm                    (2) POST /billing/balance
+264811234567 --"BAL"--> [ SMSC ] --------------> [ Ballerina short code ] --------------> [ billing API ]
      ^                     ^                              |         ^                            |
      |                     |     (3) submit_sm            |         +------ balance JSON --------+
      |                     +<-----------------------------+
      |                     |     "MTC: Airtime N$47.50. 1.5 GB data, 12 SMS left..."
      +<--------------------+
        (4) the reply,       \
            and a delivery    +--> (5) deliver_sm carrying the delivery receipt for (3),
            receipt comes          correlated by the message id the SMSC returned
            back to the service
```

Step 3 is what a `smpp:Caller` parameter buys you: the service declares one on its
handler and the connector hands it a sender bound to that same session.

A bundled **mock SMSC** plays the carrier side and a **stand-in billing API** plays the
back end, so the whole thing runs on your laptop with no carrier account and nothing to
sign up for.

## Run it — from an empty laptop

Nothing to sign up for and no carrier account. Four steps, about five minutes, most of
it downloads.

### Step 1 — Install Java 17 or newer

Only the mock SMSC needs it (Ballerina ships with its own Java runtime).

Check whether you already have it:

```bash
java -version
```

If that prints `17` or higher, skip ahead. Otherwise install a JDK from
[adoptium.net](https://adoptium.net/) — pick **Temurin 17** or newer for your operating
system and run the installer.

### Step 2 — Install Ballerina

Go to [ballerina.io/downloads](https://ballerina.io/downloads/) and run the installer
for your platform (`.pkg` on macOS, `.deb`/`.rpm` on Linux, `.msi` on Windows). Then
open a **new** terminal and check it:

```bash
bal version
```

You want **Swan Lake 2201.13.x or newer**:

```
Ballerina 2201.13.4 (Swan Lake Update 13)
```

<details>
<summary>Already have an older Ballerina?</summary>

Ballerina can hold several versions side by side. Pull and select a suitable one:

```bash
bal dist pull 2201.13.4
bal dist use  2201.13.4
```

</details>

### Step 3 — Get this example

```bash
git clone https://github.com/ramith/smpp-ballerina-example.git
cd smpp-ballerina-example
```

### Step 4 — Run it

```bash
./run.sh
```

That is the whole thing. The script starts the mock SMSC, waits until it is listening,
then starts the short code — which also starts the stand-in billing API inside the same
process. The first run takes a minute or two while Gradle and Ballerina download their
dependencies; later runs start in seconds.

Press **`Ctrl-C`** to stop both.

<details>
<summary>Prefer two terminals, so each side has its own window?</summary>

```bash
# terminal 1 — the carrier side
cd mock-smsc && ./gradlew run --args="steady 2775"

# terminal 2 — the short code + billing API
cd balance_enquiry && bal run
```

Start terminal 1 first and wait for `listening on port 2775`.

</details>

### What you'll see

Every 3 seconds the mock SMSC pushes the next message in its scripted stream, so within
20 seconds you see every branch of the flow. Both sides are interleaved in the one
terminal — `[mock-smsc]` lines are the carrier, the rest is the service:

```
[mock-smsc] -> MO       'BAL' from +264811234567  (MTC prepaid subscriber)
level=INFO message="balance enquiry received" requestId="dd2edde2-…" subscriber="+264811234567" keyword="BAL"
level=INFO message="billing API: balance lookup" requestId="dd2edde2-…" msisdn="+264811234567" channel="SMS"
level=INFO message="reply sent" requestId="dd2edde2-…" to="+264811234567" messageId="1000" length=87 text="MTC: Airtime N$47.50. 1.5 GB data, 12 SMS left, valid to 2026-08-11. Recharge at *131#."
[mock-smsc] <- REPLY    id=1000 to +264811234567: "MTC: Airtime N$47.50. 1.5 GB data, 12 SMS left, valid to 2026-08-11. Recharge at *131#."
[mock-smsc] -> DLR      id=1000 stat:DELIVRD to +264811234567
level=INFO message="reply delivery receipt" subscriber="+264811234567" status="DELIVRD" messageId="1000"
...
level=WARN message="billing API rejected the enquiry" subscriber="+264855551234" status=404 body={"msisdn":"+264855551234","message":"no billing account for +264855551234"}
level=INFO message="reply sent" requestId="c044d834-…" to="+264855551234" messageId="1003" length=83 text="MTC: we could not find an account for this number. Please contact support on 12100."
level=INFO message="ignoring unrecognised keyword" keyword="HELP" subscriber="+264811234567"
```

Follow one `messageId` through it: the SMSC returns `1000` on the `submit_sm_resp`, and
the delivery receipt that arrives moments later carries that same `1000` in its
`receipted_message_id` field — which is what `sms.receiptedMessageId` surfaces and the
only correlation key SMPP guarantees.

### If something goes wrong

| What you see | What it means |
|---|---|
| `bal: command not found` | The installer finished but this terminal predates it — open a new terminal, or log out and back in. |
| `Address already in use` on 2775 | Something else holds the SMPP port. Stop it, or run the mock on another port (`./gradlew run --args="steady 2776"`) and start the service with `bal run -- -Cport=2776`. |
| `Address already in use` on 8080 | The stand-in billing API's port is taken. Free it, or point the service elsewhere with `-CbillingApiUrl=...`. |
| The service logs `SMSC session error` on a loop | The mock SMSC is not up. Start it first — `run.sh` handles this for you. |
| `unsupported distribution version` | Your Ballerina is older than 2201.13. See the expander in step 2. |

## Layout

| Folder | What it is |
|--------|------------|
| [balance_enquiry/](balance_enquiry/) | The example — a Ballerina service package. The SMPP listener lives in [sms_listener.bal](balance_enquiry/sms_listener.bal), the stand-in billing API in [billing_api.bal](balance_enquiry/billing_api.bal), the payload contract in [types.bal](balance_enquiry/types.bal). |
| [mock-smsc/](mock-smsc/) | A small [jsmpp](https://jsmpp.org/)-based mock SMSC (a standalone Gradle app) that plays the carrier. See [its README](mock-smsc/README.md). |

## WSO2 Integrator view

If you prefer to inspect the example visually, WSO2 Integrator shows both the overall
service layout and the `onDeliverSm` flow in its design view.

**Service overview**

![WSO2 Integrator service overview](docs/images/service-view.png)

**`onDeliverSm` flow**

![WSO2 Integrator onDeliverSm flow](docs/images/function-view.png)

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

Delivery receipts are no longer scripted: because every reply asks for one
(`registeredDelivery`), the mock pushes a DLR back for each `submit_sm` it accepts,
carrying the same message id it returned. So the receipt you see always belongs to a
message this service really sent.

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

Replies go out over the **same session** the enquiry arrived on. The handler declares a
second parameter:

```ballerina
remote function onDeliverSm(smpp:Sms sms, smpp:Caller caller) returns error? {
    smpp:SubmitResult r = check caller->submit({
        destAddr: "264811234567",
        shortMessage: "MTC: Airtime N$47.50.",
        registeredDelivery: smpp:ON_SUCCESS_OR_FAILURE
    });
}
```

Three things that matter in practice, all visible in
[sms_listener.bal](balance_enquiry/sms_listener.bal):

- **It needs `bindType: smpp:TRANSCEIVER`.** A receiver bind cannot transmit; `submit`
  on one fails immediately with an error naming the fix.
- **Addresses change form.** SMPP carries international addresses *without* the leading
  `+` — the type-of-number field means "international" — so the service converts to
  E.164 for the REST API and back again for the reply.
- **A failed reply is not a failed enquiry.** `reply()` logs the failure rather than
  returning it, because NACKing would make the SMSC redeliver the *enquiry* and ask
  billing the same question again. `ErrorDetail.possiblySubmitted` is what tells you
  whether re-sending could duplicate the SMS, and `LINK_ABANDONED` means this listener
  will not recover at all.

This needs `ramith/smpp` **1.1.1 or newer**; before that the connector was receive-only
and the reply had to go out through a separate gateway.
