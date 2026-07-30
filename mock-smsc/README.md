# Mock SMSC (test harness)

A tiny [jsmpp](https://jsmpp.org/)-based **mock SMSC** that plays the carrier side of the
[balance-enquiry example](../balance_enquiry/), so it can run end to end without a real
carrier account. It is **not** a production SMSC: it accepts any bind (receiver or
transceiver) and then pushes a scripted stream of inbound PDUs at the bound client.

It is a standalone Gradle application — nothing in it depends on the Ballerina package.

## Run

```bash
./gradlew run --args="<scenario> [port]"
```

| Scenario | What it does |
|----------|--------------|
| `steady` (default) | Accepts the bind, then every 3s pushes the next message in the enquiry stream below, forever. |
| `flaky` | Accepts the bind, pushes three enquiries, then **hard-drops** the link — so the client exercises its rebind/backoff logic and its `onError` handler. Then re-accepts and repeats. |

The port defaults to `2775`. Stop it with `Ctrl-C`.

## The enquiry stream

Subscribers text short code **1200**. Prefixes follow the Namibian numbering plan:
`+264 81` is MTC, `+264 85` is TN Mobile.

| Inbound PDU | From | Why it is in the stream |
|-------------|------|-------------------------|
| MO `BAL` | `+264811234567` | Prepaid subscriber — the happy path. |
| MO `BALANCE` | `+264812345678` | Postpaid subscriber — same flow, different reply wording. |
| MO `saldo` | `+264814567890` | Afrikaans keyword in lower case — exercises keyword normalisation. |
| MO `BAL` | `+264855551234` | Has no billing account, so the example's REST call gets a 404. |
| MO `HELP` | `+264811234567` | A keyword the short code does not own — never reaches the REST API. |

Delivery receipts are not in this rotation. They are pushed in response to the replies
the example actually submits (see **The send side** below), so a receipt always belongs
to a real message rather than being scripted theatre.

To change what the SMSC pushes, edit the `STREAM` array in
[src/main/java/MockSmsc.java](src/main/java/MockSmsc.java).

## The send side

Since `ramith/smpp` 1.1.x the example replies over the same session, so this mock plays
the carrier's send side too. Each `submit_sm` is accepted, allocated a message id
(counting up from `1000`, as a real SMSC allocates them), and answered with that id on
the `submit_sm_resp`. When the reply asked for a delivery receipt, the mock then pushes
one back carrying the **same id** in the `receipted_message_id` TLV — the field the
example correlates on.

Worth knowing if you adapt this: returning `null` from `onAcceptSubmitSm` is not a
harmless no-op. jsmpp dereferences the result when writing the response, so the submit
would never be answered and the client would hang until its transaction timeout. The
other operations (`submit_multi`, `query_sm`, …) still return `null` because nothing in
the example calls them.
