# Adding `submit_sm` (outbound SMS) to `ramith/smpp`

**Status:** design report / handoff. No code written. **All six open design questions are
settled — see §10.** §11 lists the limitations those decisions create, which must be written
into the connector's own documentation so they're visible to users and to whoever fixes them.
**Target repo:** [`ramith/smpp-workspace`](https://github.com/ramith/smpp-workspace) — the connector at `smpp/`.
**Written against:** `smpp@1.0.1` as published on Central, `main` of smpp-workspace as of 2026-07-28.
**Audience:** the implementing session, which has the smpp-workspace repo but not the conversation this came from.

## Why this exists

`ramith/smpp` is a receive-only trigger. It binds as an SMPP receiver/transceiver and
dispatches inbound PDUs, but exposes no way to send. That blocks the single most common
short-code use case: **receive an MO message and reply to it**.

This came out of building a balance-enquiry example (a Namibian operator's `1200` short
code: subscriber texts `BAL` → connector receives → REST call to billing → reply SMS). The
example works end to end except the last hop — it composes the reply text and logs it,
because the connector cannot submit. The connector's own `examples/two-way-sms` has the
same hole and says so in its README.

Closing it needs `submit_sm`, and the payoff is bigger than one example: with a returned
`message_id`, the existing delivery-receipt support finally has something to correlate
against, so the full MO → REST → MT → DLR circuit becomes expressible.

This report is intended as the input to **Phase 2 — Plan** in `docs/development-process.md`.
Follow the repo's existing process from there; don't treat this as a substitute for it.

---

## 1. Does jsmpp support it? Yes — verified

The connector pins **jsmpp 3.0.2** (`smpp/gradle.properties:13`) against **ballerinaLangVersion
2201.13.0** (`:7`). I inspected that exact jar with `javap`; these are real signatures, not
recalled from memory:

```java
// org.jsmpp.session.SMPPSession — the same class NativeListener already holds
public SubmitSmResult submitShortMessage(
    String serviceType,
    TypeOfNumber sourceAddrTon, NumberingPlanIndicator sourceAddrNpi, String sourceAddr,
    TypeOfNumber destAddrTon, NumberingPlanIndicator destAddrNpi, String destinationAddr,
    ESMClass esmClass, byte protocolId, byte priorityFlag,
    String scheduleDeliveryTime, String validityPeriod,
    RegisteredDelivery registeredDelivery, byte replaceIfPresentFlag,
    DataCoding dataCoding, byte smDefaultMsgId, byte[] shortMessage,
    OptionalParameter... optionalParameters)
  throws PDUException, ResponseTimeoutException, InvalidResponseException,
         NegativeResponseException, IOException;
```

```java
// org.jsmpp.session.SubmitSmResult
public String getMessageId();
public OptionalParameter[] getOptionalParameters();
```

`getMessageId()` is the `message_id` from `submit_sm_resp` — the value that later appears as
`id:` in the DLR body. Note that jsmpp 2.x returned a bare `String` from
`submitShortMessage`; **3.x returns `SubmitSmResult`**. Any jsmpp snippet found online may
show the old shape.

Also present on `SMPPSession`, should you want them later: `submitMultiple`,
`queryShortMessage`, `cancelShortMessage`, `replaceShortMessage`.

### What jsmpp does *not* give you

Two gaps that will shape the work — both verified by inspecting the jar contents:

| Need | Status in jsmpp 3.0.2 |
|---|---|
| GSM 03.38 (7-bit) **encoder** | **Absent.** The jar has only `org.jsmpp.bean.Alphabet` (the `data_coding` constant enum). No charset/codec class. You must write the encoder. |
| Long-message splitting | **Partial.** `org.jsmpp.bean.LongSMS.splitMessage8Bit(byte[]) → byte[][]` only. 8-bit UDH concatenation; nothing for 7-bit packed. |

The connector already has the *decode* half of the first gap —
`Dispatcher.decodeGsm0338Unpacked` (`Dispatcher.java:~471`) plus the `data_coding` switch at
`~457`. The encoder is its inverse and belongs beside it.

---

## 2. What already exists (and helps)

The groundwork is better than you'd expect. Nothing here needs redesigning.

**The bind types are already declared.** `types.bal:7` defines the full `BindType` enum
including `TRANSMITTER` and `TRANSCEIVER`; `types.bal:21` narrows to
`ListenerBindType = RECEIVER|TRANSCEIVER`. A transceiver bind is *already* a legal listener
config, and a TRX session is bidirectional. Nothing blocks submitting on it today.

**The session is reachable.** `NativeListener` stores it as native data on the Ballerina
`Listener` object:

| Key | Type | Where |
|---|---|---|
| `smpp.session` | `AtomicReference<SMPPSession>` | `NativeListener.java:38`, set at `:98` |
| `smpp.dispatcher` | `Dispatcher` | `:39` |
| `smpp.config` | `BMap<BString, Object>` | `:40` |
| `smpp.state` | `AtomicReference<ListenerState>` | `:42` |

**Errors have a house style.** `ModuleUtils.createError(String)` — used throughout
`NativeListener` (`:107`, `:126`, `:150`, `:419`). Ballerina side: `public type Error distinct error;`
(`types.bal:294`).

**Dispatch is centralised.** `Dispatcher` calls the service via
`runtime.callMethod(svc, method, meta, sms)` at two sites — the ASYNC virtual-thread path
(`~607`) and the SYNC path (`~628`) — with `StrandMetadata(false, null)`.

**There is a real test double.** `smpp/native/src/testBridge/.../MockSmsc.java` +
`MockSmscBridge.java` expose 18 static bridge methods to Ballerina tests (`openMock`,
`awaitNextBind`, `sendDeliverSm`, `sendDeliveryReceipt`, `sever`, `peerUnbind`,
`setTransactionTimer`, …), wrapped by `smpp/ballerina/tests/mocksmsc.bal`. 21 test files
already exist. You will extend this, not build it.

---

## 3. The design decision

**Where does `submit` live?** This is the only genuinely contested question; everything else
follows from it.

### Option A — `smpp:Caller` passed to the remote method ✅ recommended

```ballerina
remote function onDeliverSm(smpp:Caller caller, smpp:Sms sms) returns error? {
    string messageId = check caller->submit({
        destAddr: sms.sourceAddr,
        shortMessage: "MTC: Airtime N$47.50. Valid to 2026-08-11.",
        requestDeliveryReceipt: true
    });
}
```

- Matches the established Ballerina pattern for replying on the session a message arrived
  on (`http:Caller`, `websocket:Caller`, gRPC callers). Users will already know it.
- Reuses the single TRX session. No second bind, no second set of credentials.
- Scopes the capability where it makes sense: you reply *to* something.
- Cheap: the session is already there, the dispatch path is already there.

### Option B — a `submit` method on `Listener`

Least code. But a "listener" that sends reads wrong, and it's callable from anywhere in the
program with no inbound context — including before `start()` and after `gracefulStop()`,
which you'd then have to guard.

### Option C — a standalone `smpp:Client` with its own bind

Genuinely needed *eventually*, for MT-only applications (bulk send, no inbound at all) —
a case A cannot serve, since with no inbound message there is no caller. But it means
reimplementing everything `NativeListener` already does: bind lifecycle, `enquire_link`
keepalive, rebind with backoff, graceful stop, TLS. Starting here means two copies of the
rebind logic.

### Recommendation

**Ship A first. Do C in a later sprint, and only after extracting the session lifecycle out
of `NativeListener` into a shared connection type that both `Listener` and `Client` own.**
A is the smallest change that unblocks the dominant use case; C without the refactor is a
maintenance trap.

### Backward compatibility — important

The package is published at 1.0.1. Existing services declare `onDeliverSm(smpp:Sms sms)`.

**Make the `Caller` parameter opt-in**, detected by inspecting the method's parameter list,
so both arities dispatch correctly:

- `onDeliverSm(smpp:Sms sms)` — keeps working, unchanged
- `onDeliverSm(smpp:Caller caller, smpp:Sms sms)` — new, gets the caller

Opt-in makes this a **minor** release (1.1.0). Making the parameter mandatory would break
every existing user and force 2.0.0. `Dispatcher.attach` currently validates by method
*name* only (`Dispatcher.java:216-231`, collecting `objType.getMethods()` into a name set) —
it never looks at parameters. `MethodType` is already imported (`Dispatcher.java:8`), so
`method.getParameters().length` is right there.

---

## 4. Proposed public API

Reflects the decisions in §10. Sketch, not final — argue with it during Phase 1/2 review.

```ballerina
# How the short message is encoded on the wire, and hence the PDU's `data_coding`.
# GSM 03.38 (7-bit) is NOT offered in this release — see §11.1.
public enum Encoding {
    # Latin-1. data_coding 0x03. The default: covers English, Afrikaans and most
    # Western European text, and jsmpp needs no help to produce it.
    LATIN1,
    # UCS-2 big-endian. data_coding 0x08. Any script, but halves capacity to 70 characters.
    UCS2
}

# Address type-of-number.
#
# Deliberately a union of string singletons rather than an `enum`: Ballerina enum members
# are module-level constants, and `UNKNOWN` and `NATIONAL` appear in BOTH this and
# `NumberingPlan`. Declaring both as enums is a redeclared-symbol error. Member names match
# `org.jsmpp.bean.TypeOfNumber` exactly so the native layer can use `valueOf(name)`.
public type TypeOfNumber "UNKNOWN"|"INTERNATIONAL"|"NATIONAL"|"NETWORK_SPECIFIC"
                        |"SUBSCRIBER_NUMBER"|"ALPHANUMERIC"|"ABBREVIATED";

# Address numbering-plan indicator. Same rationale and mapping as `TypeOfNumber`, against
# `org.jsmpp.bean.NumberingPlanIndicator`.
public type NumberingPlan "UNKNOWN"|"ISDN"|"DATA"|"TELEX"|"LAND_MOBILE"|"NATIONAL"
                        |"PRIVATE"|"ERMES"|"INTERNET"|"WAP";

# An outbound short message (`submit_sm`).
public type OutboundSms record {|
    # Recipient MSISDN. E.164 without the leading `+` for `INTERNATIONAL`.
    string destAddr;
    # Sender address; defaults to `ConnectionConfig.sourceAddr` when omitted.
    string sourceAddr?;
    # The message text. Any length; see `allowSplit`.
    string shortMessage;
    # Permit splitting into UDH-concatenated parts when the text will not fit one PDU.
    # Off by default because the carrier bills each part separately — a message that
    # silently becomes three costs three times as much. Left off, an oversize message is
    # an error you can see rather than a bill you cannot. See §11.2.
    boolean allowSplit = false;
    # Ask the SMSC for a delivery receipt. The DLR arrives later on `onDeliverSm`
    # with `deliveryReceipt == true` and `receipt.id` matching the returned message id.
    boolean requestDeliveryReceipt = false;
    # Wire encoding; determines `data_coding`.
    Encoding encoding = LATIN1;
    # Destination address type-of-number / numbering plan.
    TypeOfNumber destAddrTon = "INTERNATIONAL";
    NumberingPlan destAddrNpi = "ISDN";
    # How long the SMSC should keep trying, in seconds. `()` = the SMSC's default.
    decimal? validityPeriod = ();
|};

# The detail carried by a `submit` failure, so callers can act without learning the SMPP
# status table.
public type SubmitErrorDetail record {|
    # The SMPP `command_status` from `submit_sm_resp`, or `()` if the failure was local
    # (timeout, link down) rather than an SMSC rejection.
    int? commandStatus;
    # Its spec name, e.g. `"ESME_RTHROTTLED"`. `()` when `commandStatus` is `()`.
    string? commandStatusName;
    # Whether retrying the same message could plausibly succeed. See the table in §7.
    boolean retriable;
|};

# Replies on the SMSC session an inbound message arrived on. Obtained by declaring it as
# the first parameter of a remote method; never constructed directly.
public isolated distinct client class Caller {
    # Submits a short message (`submit_sm`) and waits for `submit_sm_resp`.
    #
    # + sms - the message to send; errors if it needs splitting and `allowSplit` is false
    # + return - one `message_id` per part, in order — a single-element array for a message
    #   that fits one PDU. Correlate delivery receipts against these. Or an `Error`.
    remote isolated function submit(OutboundSms sms) returns string[]|Error;
}
```

Deliberate choices worth defending or overturning:

- **Do not reuse `Sms` for outbound.** It carries `deliveryReceipt`, `receipt`,
  `shortMessageBytes` and a decoded-on-receive `properties` map — all meaningless when
  sending. A separate record keeps both honest.
- **Return `string` (the message id), not `()`.** This is what makes DLR correlation
  possible and is the whole reason the receive side's receipt parsing becomes useful.
- **Named TON/NPI values, not raw `int`s.** The inbound side reports these as raw `int`s in
  `Sms.properties` (`types.bal:220`), but that is an untyped grab-bag, not a typed field, so
  there is no real clash — and defaults mean most users never touch them. Aligning the
  inbound side is deliberately out of scope; see §11.5.
- **New `ConnectionConfig` field: `sourceAddr`** (the short code / sender ID), so callers
  don't repeat it per message. Add validation in `validateConfig` (`listener.bal:~100`).

---

## 5. Implementation plan

### Phase 1 — `Caller.submit` on a transceiver bind

| # | File | Change |
|---|---|---|
| 1 | `smpp/ballerina/types.bal` | Add `Encoding`, `OutboundSms`. Add `sourceAddr` to `ConnectionConfig`. |
| 2 | `smpp/ballerina/caller.bal` *(new)* | `Caller` client class; `submit` externs to `NativeCaller.submit`. |
| 3 | `smpp/ballerina/listener.bal` | Validate `sourceAddr` in `validateConfig`. Extend the `Service` type docs to describe the two-arity contract. |
| 4 | `smpp/native/.../NativeCaller.java` *(new)* | `submit(BObject caller, BMap<BString,Object> sms)`. Reads the session, encodes, calls `submitShortMessage`, maps exceptions, returns the message id as `BString`. |
| 5 | `smpp/native/.../Dispatcher.java` | In `attach` (`:216`), inspect `method.getParameters().length` and record the arity per method. At the two `callMethod` sites (`~607`, `~628`), pass `caller, sms` for the 2-arity form and `sms` for 1-arity. |
| 6 | `smpp/native/.../NativeListener.java` | Construct one `Caller` BObject at `initListener` (or first attach), hand it to the `Dispatcher`. Store under a new native-data key, e.g. `smpp.caller`. |
| 6b | `caller.bal` + `NativeCaller.java` | Splitting inside `submit`, gated on `OutboundSms.allowSplit` (default `false`): over one PDU with the flag off is an error raised before anything reaches the wire; with it on, split via `LongSMS.splitMessage8Bit` and submit each part in order. One method, so a caller whose message length varies never has to measure and branch. |
| 7 | `smpp/ballerina/Module.md`, `Package.md` | Add the `## Known limitations` section from §11, and drop the "receive-only" framing. Part of Phase 1, not a follow-up — it is how the deferred work stays visible. |
| 8 | doc comments on `submit`, `OutboundSms.shortMessage`, `Encoding`, `maxConcurrentDispatch` | The per-construct half of §11, so each limitation surfaces in the IDE where it bites. |
| 9 | GitHub issues | One per §11 item, referenced by number from the doc text. |

The GSM 03.38 encoder (`smpp/native/.../Gsm0338.java`, or folded into `Dispatcher` beside its
existing decoder) is **deliberately not in Phase 1** — see decision 2 and §11.1.

**One `Caller` per listener is enough.** It holds only the session reference; nothing is
request-scoped. Don't allocate one per PDU.

### Phase 2 — standalone `smpp:Client` (later sprint)

Prerequisite refactor: lift bind/rebind/keepalive/stop out of `NativeListener` into a shared
connection type. Then `Client` is a thin `bind_transmitter` wrapper over it. Do not attempt
before Phase 1 ships.

---

## 6. Things that will bite you

Ordered by how likely they are to cost you a day.

### 6.1 The session is swapped on rebind — never cache it

`smpp.session` is an `AtomicReference<SMPPSession>` (`NativeListener.java:98`) and
`attemptRebind` (`:345`) **replaces its contents**. A `Caller` that grabs the `SMPPSession`
at construction will submit on a dead socket after the first reconnect — and it will look
like an intermittent, load-dependent bug.

**Read through the `AtomicReference` on every submit.** Then decide, explicitly, what
`submit` does while a rebind is in flight: fail fast with a distinguishable error, or block
briefly? Fail fast is easier to reason about and easier to test; say so in the docs either
way.

### 6.2 GSM-7 encoding is yours to write

No encoder in jsmpp (§1). The escape-table characters are where implementations go wrong:
`€ [ ] { } \ ~ | ^` each occupy **two** septets. Get it wrong and subscribers see mojibake,
or the message silently truncates.

**Decided (§10.2) — and closed, not deferred.** Sending is `LATIN1` and `UCS2` only, both
`String.getBytes` with the right charset, `LATIN1` default. A packed-septet encoder fails the
owner's second rule and was already ruled out as Sprint 7 **F3**; that ruling now extends to
sending. Do not write one. Document the gap loudly per §11.1 — an SMSC that mandates
`data_coding 0x00` is simply unsupported.

### 6.3 Long messages

A single `submit_sm` carries 140 octets — 160 GSM-7 septets, or 70 UCS-2 characters. Beyond
that you need UDH concatenation (`LongSMS.splitMessage8Bit`, 8-bit only) or the
`message_payload` TLV.

**Decided (§10.1):** one `submit`, returning `string[]` (one id per part), with splitting
gated on `OutboundSms.allowSplit` — default `false`. Over one PDU with the flag off is an
error raised *before* anything goes on the wire, so a rejected message is never partially
sent; there is a test for exactly that. With the flag on, split via
`LongSMS.splitMessage8Bit`.

A single method matters more than it first appears: message length is often dynamic (the
balance-enquiry reply's length depends on the balances), so a two-method API would force the
caller to measure the text and branch at every call site.

Splitting passes the owner's two rules because jsmpp supports it; inbound *reassembly* was
dropped as Sprint 7 **F1** because jsmpp does not. Same test, opposite answer — document the
two together (§11.2) so the asymmetry reads as a consequence rather than an oversight.

### 6.4 Throttling

Carriers cap submits per second and answer `ESME_RTHROTTLED` past the cap. The inbound path
already models this idea — `maxConcurrentDispatch` exhaustion returns
`STAT_ESME_RTHROTTLED` (`Dispatcher.java:~589`).

**Decided (§10.3):** no limiter in the connector. Surface `ESME_RTHROTTLED` as a
*distinguishable, retriable* error and let the caller pace. A limiter can be added later
without breaking anyone. Document the gap per §11.3.

### 6.5 Concurrency and the transaction timer

`submitShortMessage` is **synchronous** — it blocks until `submit_sm_resp` arrives or the
transaction timer fires. jsmpp matches responses by `sequence_number`, so concurrent submits
on one session should be fine, **but verify this under load rather than assuming it** — it
interacts with `maxConcurrentDispatch`, since in SYNC mode a handler that submits is holding
a dispatch permit while it blocks. A slow SMSC could stall inbound dispatch entirely.

Worth an explicit test: N concurrent handlers each submitting, against a mock with a
deliberately slow `submit_sm_resp`.

### 6.6 Bind-state guard

jsmpp will reject a submit on a session that isn't `BOUND_TX`/`BOUND_TRX`. Return a clear
error for `bindType: RECEIVER` rather than letting a jsmpp exception leak. This **cannot**
be caught at compile time — `bindType` comes from `configurable` values — so it's a runtime
check with a good message: name the offending config field and the fix.

### 6.7 Both mock SMSCs need submit support before any test can pass

- `smpp/native/src/testBridge/.../MockSmsc.java` — grep finds **no** `onAcceptSubmitSm` at
  all. Submit handling has to be added, plus a bridge method (e.g.
  `mockSmscAwaitNextSubmit(mockId, connectionId, timeoutMillis)`) so tests can assert on what
  arrived, and one to force a negative response for the error-mapping tests.
- The example repo's standalone mock (`mock-smsc/src/main/java/MockSmsc.java` in
  smpp-ballerina-example) has a `NoOpListener` whose `onAcceptSubmitSm` **returns `null`** —
  it must return a real `SubmitSmResult` with a generated message id, and ideally print the
  MT so the example's round trip is visible.

---

## 7. Error mapping

This is most of what makes the connector more valuable than a raw jsmpp wrapper: the caller
needs to distinguish *retry* from *don't bother*.

`NegativeResponseException.getCommandStatus()` carries the SMPP `command_status`. Surface it
in the error detail — don't flatten everything into one opaque message.

| `command_status` | Meaning | Caller should |
|---|---|---|
| `ESME_RTHROTTLED` | Over the contracted TPS | Back off and retry |
| `ESME_RMSGQFUL` | SMSC queue full | Back off and retry |
| `ESME_RSUBMITFAIL` | Submit failed, unspecified | Retry with caution |
| `ESME_RINVDSTADR` | Invalid destination address | **Never retry** — bad MSISDN |
| `ESME_RINVSRCADR` | Invalid source address | **Never retry** — fix config |
| `ESME_RINVMSGLEN` | Message too long | **Never retry** — split it |
| `ESME_RINVBNDSTS` | Wrong bind state for this operation | **Never retry** — bug |

Use jsmpp's `SMPPConstant.STAT_*` constants rather than hex literals; don't hand-transcribe
values from the spec.

The other four checked exceptions want distinct treatment too: `ResponseTimeoutException`
(transient — the SMSC may still have accepted it, so retrying risks a duplicate; say so in
the docs), `IOException` (link is gone, a rebind is probably already underway),
`PDUException` and `InvalidResponseException` (programming/interop bugs, not worth retrying).

**Suggestion:** give `Error` a detail record with `commandStatus` (int) and
`commandStatusName` (string), and consider a `retriable` boolean so users don't have to
memorise the table. Whether that belongs in the connector or the user's code is a real
design question — raise it in review.

---

## 8. Test plan

`docs/qa-strategy.md` defines the levels; slot into them rather than inventing a new scheme.

**Level 2.1 — JUnit, pure native logic, no session.** The GSM-7 encoder is a perfect fit:
round-trip every character in the default alphabet plus the escape table against the existing
decoder, and assert the packed-septet byte layout against known vectors. Also `OutboundSms` →
jsmpp-argument mapping, if you factor that into a pure function (worth doing).

**Level 2.2 — `bal test` integration, real jsmpp round trip.** New files alongside the
existing 21:

| Test | What it pins |
|---|---|
| `submit_test.bal` | Happy path: submit, mock receives it, returned id matches the mock's generated id. |
| `submit_encoding_test.bal` | `LATIN1` and `UCS2` each produce the right `data_coding` (0x03 / 0x08) and the right bytes at the mock. Mirror the existing `data_coding_test.bal` matrix. Add `GSM7` rows when §11.1 is fixed. |
| `submit_too_long_test.bal` | Oversize input is rejected *before* anything reaches the mock — assert the mock received nothing. The §11.2 guarantee. |
| `submit_error_test.bal` | Mock forces each negative `command_status`; assert the mapped error and its detail. |
| `submit_bind_type_test.bal` | Submitting on a `RECEIVER` bind fails with a clear error. |
| `submit_rebind_test.bal` | **The §6.1 regression.** Submit, `sever`, wait for rebind, submit again — must succeed on the new session. This is the test that catches a cached-session bug. |
| `caller_arity_test.bal` | A 1-param `onDeliverSm` still dispatches (the backward-compat guarantee), and a 2-param one receives a working caller. |
| `submit_concurrency_test.bal` | N concurrent handlers submitting against a slow-responding mock; assert no interleaving corruption and that §6.5 behaves as documented. |

**End-to-end.** The balance-enquiry example in `smpp-ballerina-example` is a ready-made
acceptance test: switch its listener to `TRANSCEIVER`, add the `caller` parameter, replace
the `reply()` log with `caller->submit(...)`, and confirm the full MO → REST → MT → DLR loop
including receipt correlation on the returned message id. Its mock already pushes a DLR whose
`id:0123456789` currently correlates with nothing.

---

## 9. Docs to update

Bundled docs are part of the published package — don't let them lag.

- `smpp/ballerina/Module.md` and `Package.md` — both currently describe a **receive-only
  trigger**. That framing changes. Both also need the new **`## Known limitations`** section
  from §11; `Package.md` is what renders on Central, so it is the one users actually read
  before adopting.
- `docs/architecture.md` — `### Bind modes` (`:161`) and `## Service contract` (`:270`) need
  the transceiver/submit story and the two-arity remote-method contract.
- `examples/two-way-sms/README.md` — explicitly says the connector can't send the reply.
  This is the example that most wants rewriting once Phase 1 lands.
- `examples/README.md` — the framing paragraph makes the same receive-only claim.

---

## 10. Decisions

Settled 2026-07-29 by the package owner. Implement to these; reopen only with a reason.

| # | Question | Decision | Consequence |
|---|---|---|---|
| 1 | Long messages: split or reject? | **One `submit` returning `string[]`, splitting gated on `allowSplit` (default `false`).** | Billing stays explicit, and a caller with variable-length text never has to measure and branch. §11.2 |
| 2 | Wait for the GSM 7-bit encoder? | **No — and now closed, not deferred.** Ship `LATIN1` + `UCS2`; default `LATIN1`. | A packed-septet encoder fails the owner's two rules. §11.1 |
| 3 | Rate limiting in the connector? | **No.** Report throttling clearly and let the caller pace. | A limiter can be added later without breaking anyone. §11.3 |
| 4 | Structured error detail? | **Yes.** `commandStatus`, `commandStatusName`, `retriable`. | See `SubmitErrorDetail` in §4 and the table in §7. |
| 5 | Sending during a rebind? | **Fail fast** with a distinguishable error. | Caller decides whether to queue or retry. §11.4 |
| 6 | TON/NPI as numbers or names? | **Names**, as string-singleton unions (not `enum` — see §4). | Inbound stays numeric for now. §11.5 |

Decisions 2, 3 and 5 each trade completeness for shipping sooner. That is the right call for
a 1.1.0, **provided the gaps are visible to users rather than discovered at runtime** — which
is what §11 is for.

### The owner's two rules

Sprint 7 of `docs/sprint-plan.md` established a governing principle that outranks anything in
this report:

> The connector must not do anything jsmpp doesn't / can't do — jsmpp is mature, widely used,
> and authoritative. The connector stays a faithful thin wrapper.

Operationally: **do it only if it is in the SMPP spec AND supported by jsmpp.** Judged against
that,

- **`submit_sm` passes both** — SMPP v3.4 §4.4, and `SMPPSession.submitShortMessage`. The
  feature is legitimate.
- **Outbound splitting passes both** — jsmpp has `LongSMS.splitMessage8Bit`. Note this is the
  mirror of Sprint 7's **F1**, where inbound UDH *reassembly* was dropped precisely because
  jsmpp does *not* support it. Same test, opposite answer.
- **GSM 7-bit encoding fails the second rule** — no packed-septet codec in jsmpp. Already
  ruled out as Sprint 7 **F3** and in Sprint 5. Confirmed to extend to sending. §11.1.
- **Rate limiting fails both** — not an ESME obligation in the spec, not a jsmpp feature.

The execution plan derived from this report is `sprint-8-outbound-sms.md`, formatted as a
drop-in section for `docs/sprint-plan.md`.

---

## 11. Limitations to carry in the connector's own documentation

Every decision above leaves a gap. These must be written into the **connector's published
documentation**, not just this report — a user hitting one should find it explained, and
whoever picks up the work later should find it already scoped.

**Where to put them.** Three places, all of which ship with the package:

1. A **`## Known limitations`** section in `smpp/ballerina/Module.md`, mirrored in
   `Package.md` (this is what renders on Central — it is the page users actually read).
2. **API doc comments** on the specific construct, so it surfaces in the IDE at the moment
   it matters — on `submit`, on `OutboundSms.shortMessage`, on `Encoding`.
3. A **tracking issue per limitation**, referenced by number from the doc text, so "someday"
   has an address.

Do all three. A limitation documented only in Module.md is invisible in the IDE; one
documented only in a doc comment is invisible to someone evaluating the package.

### 11.1 No GSM 7-bit (GSM 03.38) encoding

**What.** Outbound messages can be `LATIN1` or `UCS2` only. GSM 7-bit — the default alphabet
most carriers expect, and the one the *receive* side can already decode
(`Dispatcher.decodeGsm0338Unpacked`) — cannot be produced.

**Why it matters to a user.** Latin-1 sends `data_coding 0x03`. Some SMSCs will reject that,
some will transcode it, and some carriers bill it as a non-default alphabet. Non-Latin
scripts must use `UCS2`, which cuts capacity from 160 to 70 characters and so costs more per
message.

**Status: closed, not deferred.** jsmpp 3.0.2 ships no GSM 03.38 encoder (verified — §1), so
writing one fails the owner's second rule. This has now been ruled out three times: Sprint 5
("packed 7-bit is out of scope"), Sprint 7 **F3** ("not in jsmpp core"), and this sprint,
which confirms the ruling extends from receiving to sending.

**This is a real interop risk, not a cosmetic gap.** An SMSC that mandates `data_coding 0x00`
cannot be submitted to at all. Say so where an evaluator will see it — the top of the
limitations section, not a footnote.

**If it is ever reopened** (a carrier forces it), the work is the inverse of
`decodeGsm0338Unpacked` *plus* septet packing, which the existing decoder does not do — the
escape-table characters (`€ [ ] { } \ ~ | ^`, two septets each) are where implementations go
wrong. Sized in the backlog at 2–4 days so the cost is discoverable.

**Suggested doc wording:**
> Outbound messages are encoded as Latin-1 (`data_coding 0x03`) or UCS-2 (`0x08`). The GSM
> 7-bit default alphabet (`0x00`) is **not supported for sending** — jsmpp provides no
> packed-septet encoder, and this connector deliberately adds no protocol logic jsmpp lacks.
> Receiving GSM-7 *is* supported, via the opt-in `decodeGsm7` setting. **If your SMSC only
> accepts `data_coding 0x00`, this connector cannot submit to it.** Tracked in #NNN.

### 11.2 Splitting is opt-in, not automatic

**What.** One PDU carries 140 octets — 140 Latin-1 characters or 70 UCS-2. Longer text is an
error unless `OutboundSms.allowSplit` is set, in which case `submit` sends UDH-concatenated
parts and returns one message id per part.

**Why opt-in rather than automatic.** Each part is billed separately, so silent splitting is
a silent multiplier on cost. Real replies overflow easily: the balance-enquiry example's reply
(`"MTC: Airtime N$47.50. 1.5 GB data, 12 SMS left, valid to 2026-08-11. Recharge at *131#."`)
is 87 characters — comfortable, but add one bundle line and it isn't. The flag puts the
decision in the code, at the call site, where a reviewer can see it.

**Why one method rather than `submit` + `submitLong`.** Message length is frequently dynamic
— that same reply's length depends on the balances — so a two-method API would make callers
measure the text and branch before every send. The flag is set once per call site and covers
any length.

**Doc note:** state the exact limit per encoding, and that the error is raised *before*
anything reaches the wire, so a rejected message is never partially sent. There is a test
asserting exactly that.

**Symmetry worth documenting.** The connector does not *reassemble* inbound concatenated
messages — Sprint 7 dropped that as **F1**, because jsmpp does not support it. Outbound
splitting it does support (`LongSMS.splitMessage8Bit`), hence the asymmetry. Document the two
together so it reads as a jsmpp-support consequence rather than an oversight.

> Note the symmetry with an existing limitation: the connector does not *reassemble* inbound
> concatenated messages either (it exposes `udhi` in `Sms.properties` and leaves it to you).
> Document the two together — a user reading about one wants to know about the other.

### 11.3 No built-in rate limiting

**What.** The connector does not pace submits. Exceed the carrier's contracted throughput
and the SMSC answers `ESME_RTHROTTLED`, surfaced as a retriable error.

**Why it matters.** A loop calling `submit` will hit the cap and start failing. Nothing in
the connector prevents it or backs off.

**To fix.** A `maxSubmitsPerSecond` setting on `ConnectionConfig` with a token-bucket pacer.
Additive.

**Suggested doc wording:**
> This connector does not enforce your carrier's throughput cap. Sending faster than your
> contracted rate produces `ESME_RTHROTTLED` errors with `retriable: true` — pace your own
> sends, or back off on that status. Tracked in #NNN.

### 11.4 Sending fails while the connection is re-establishing

**What.** After an unexpected drop, `submit` fails immediately with a distinguishable
"not connected" error for the whole rebind window — which, with the default `RebindPolicy`,
backs off up to 60 seconds.

**Why it matters.** This is *deliberate*, not a bug, but it will surprise anyone who assumes
the connector queues. Messages submitted during an outage are lost unless the caller retains
them.

**To fix / revisit.** An optional bounded wait, or an internal outbound queue with a
configurable depth. Note the second one is a much bigger commitment: it raises durability
questions the connector currently has no answer to.

**Suggested doc wording:**
> If the SMSC session has dropped and the connector is rebinding, `submit` fails immediately
> rather than waiting — it does **not** queue. Use `onError` to detect the outage and hold
> outbound messages yourself if you cannot lose them.

Make the error easy to match on. Users will branch on exactly this.

### 11.5 Address types are named when sending, numeric when receiving

**What.** Outbound uses `"INTERNATIONAL"`; inbound reports `sourceAddrTon == 1` in the
untyped `Sms.properties` map. Same concept, two representations.

**Why deferred.** Changing `Sms.properties` affects every published 1.0.x user.

**To fix.** Promote the address fields out of `properties` into typed fields on `Sms` using
the same `TypeOfNumber`/`NumberingPlan` types. Breaking — schedule it for 2.0.0.

**Doc note:** cross-reference both directions so the asymmetry reads as a known state rather
than an oversight.

### 11.6 A submitting handler holds a dispatch permit (SYNC mode)

**What.** `submitShortMessage` blocks until `submit_sm_resp` arrives. In `SYNC` response mode
a handler that submits therefore occupies one of `maxConcurrentDispatch` slots for the whole
round trip. A slow SMSC can stall *inbound* dispatch.

**Why it matters.** It is the non-obvious failure mode of the reply pattern this whole
feature exists to enable — and the symptom (inbound messages backing up, `ESME_RTHROTTLED`
returned to the SMSC) looks nothing like the cause.

**To fix.** Verify the real behaviour under load first (§6.5) — this may need a separate
submit thread pool, or just clear guidance to raise `maxConcurrentDispatch` when handlers
submit.

**Doc note:** put this in the `maxConcurrentDispatch` field documentation, not only in
Module.md. That is where someone tuning it will be looking.

---

## Appendix — how the jsmpp claims were verified

Reproduce any of this before trusting §1:

```bash
JAR=$(find ~/.gradle/caches -name "jsmpp-3.0.2.jar" | head -1)

javap -cp "$JAR" org.jsmpp.session.SMPPSession | grep -i submit
javap -cp "$JAR" org.jsmpp.session.SubmitSmResult
javap -cp "$JAR" org.jsmpp.bean.LongSMS

# No GSM 03.38 codec — only the Alphabet enum:
unzip -l "$JAR" | grep -iE "0338|gsm7|Alphabet"
```

Everything in §2 came from reading `smpp/native/src/main/java/io/ballerinax/smpp/*.java`,
`smpp/ballerina/{types,listener}.bal`, and `smpp/gradle.properties` at `main`. Line numbers
are from that revision and will drift — treat them as pointers, not addresses.

Two claims are **not** verified and are flagged as such in the text: jsmpp's thread-safety
for concurrent submits on one session (§6.5), and the exact `SMPPConstant.STAT_*` values
(§7). Confirm both in code rather than taking this document's word.
