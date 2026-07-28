# balance_enquiry

The example package: an SMS self-service short code that answers balance enquiries.

| File | What it holds |
|------|---------------|
| [sms_listener.bal](sms_listener.bal) | The `ramith/smpp` listener. Receives each `deliver_sm`, extracts the keyword, calls the billing REST API, and composes the reply SMS. |
| [types.bal](types.bal) | The request/response contract with the billing API. |
| [billing_api.bal](billing_api.bal) | A **stand-in** for the operator's billing API, so the example needs nothing external. Delete it and set `billingApiUrl` to use your own. |

## Run

Needs an SMSC to receive from — start the [mock SMSC](../mock-smsc/) first, or use
[`../run.sh`](../run.sh) to do both at once:

```bash
cd ../mock-smsc && ./gradlew run --args="steady 2775"   # terminal 1
bal run                                                 # terminal 2
```

## Configuration

All settings are `configurable` and default to the local mock. Override them in a
`Config.toml` next to this file:

| Setting | Default | What it is |
|---------|---------|------------|
| `host` / `port` | `localhost` / `2775` | The SMSC to bind to. |
| `systemId` / `password` | `esme` / `password` | SMPP bind credentials. |
| `billingApiUrl` | `http://localhost:8080/billing` | The billing REST API base URL. |
| `billingApiPort` | `8080` | Port the stand-in billing API listens on. Irrelevant once you delete it. |
| `senderName` | `MTC` | Brand the reply SMS is worded under. |

See the [top-level README](../README.md) for the full walkthrough, sample payloads, and
how the 4xx-vs-5xx handling maps onto the SMPP `deliver_sm_resp`.
