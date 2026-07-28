# Sprint 8 — Outbound SMS (`submit_sm`)

**Drop-in section for `smpp-workspace/docs/sprint-plan.md`.** Paste the `## Sprint 8`
section below after Sprint 7, then apply the backlog / dependency-graph / grand-total deltas
at the end of this file. Design detail lives in the companion report
`submit-sm-implementation-report.md`; this document is the execution plan only.

---

## Sprint 8 — Outbound SMS (`submit_sm`)

**Goal:** make the connector able to *reply*. Today it binds, receives, and parses delivery
receipts — but has no send path, so the single most common short-code shape (receive an MO
message, answer it) cannot be expressed. This sprint adds `submit_sm` via a `Caller` handed
to the service's remote method, and in doing so gives the Sprint-7 delivery-receipt work
something to correlate against for the first time.

**Governing-principle check (the owner's two rules — in the SMPP spec AND supported by
jsmpp):**

- **`submit_sm` — IN.** SMPP v3.4 §4.4. jsmpp: `SMPPSession.submitShortMessage(...)`,
  returning `SubmitSmResult` (verified by `javap` against the pinned jsmpp 3.0.2). Both
  filters pass.
- **Long-message splitting on send — IN.** jsmpp provides
  `org.jsmpp.bean.LongSMS.splitMessage8Bit(byte[])`. Note this is the mirror image of
  Sprint 7's **F1** ruling: inbound UDH *reassembly* was dropped because jsmpp does not
  support it, but outbound splitting it does support. Same rules, opposite outcome —
  deliberately, not inconsistently.
- **GSM 7-bit encoding on send — OUT.** Requires a packed-septet encoder, which jsmpp does
  not have. Already ruled out twice: Sprint 5 ("packed 7-bit is out of scope") and Sprint 7
  **F3**. That ruling is hereby confirmed to extend to sending. See "Accepted limitations"
  below — this one must be documented loudly, because it is an interop risk.
- **Rate limiting — OUT.** Not an SMPP-spec obligation on the ESME and not something jsmpp
  does. The connector surfaces `ESME_RTHROTTLED` as a retriable error and the application
  paces itself.

| Item | Scope | Est. |
|---|---|---|
| Outbound types + config | `OutboundSms` record, `Encoding` (`LATIN1`/`UCS2`), and `TypeOfNumber`/`NumberingPlan`. The last two are **string-singleton unions, not `enum`s**: Ballerina enum members are module-level constants and `UNKNOWN`/`NATIONAL` appear in *both* jsmpp enums, so two `enum` declarations are a redeclared-symbol error. Member names mirror `org.jsmpp.bean.*` exactly so the native side can use `valueOf(name)`. Adds `sourceAddr` to `ConnectionConfig` (the short code / sender ID) with validation in `validateConfig`, matching the existing `.bal`-before-`externInit` pattern from Sprint 1. | 4–6h |
| `Caller` + `NativeCaller.submit` | `public isolated distinct client class Caller` in a new `caller.bal`; native side reads the session, encodes the body, calls `submitShortMessage`, returns `SubmitSmResult.getMessageId()`. **Load-bearing detail:** read the `SMPPSession` through the existing `AtomicReference` (`NATIVE_SESSION`) on *every* submit — `attemptRebind` swaps its contents, so a cached reference submits to a dead socket after the first reconnect. Rejects submit on a `RECEIVER` bind with a clear error naming the config field (cannot be caught at compile time; `bindType` is `configurable`). | 8–12h |
| Arity-aware dispatch | `Dispatcher.attach` currently validates by method *name* only, never inspecting parameters. Extend it to record each method's arity (`MethodType.getParameters().length`; `MethodType` is already imported) and pass `caller, sms` for the 2-param form, `sms` for the 1-param form, at both `runtime.callMethod` sites (SYNC and the ASYNC virtual-thread path). **Opt-in is the whole point:** existing 1.0.x services keep working untouched, which is what makes this a minor release rather than 2.0.0. One `Caller` per listener — it holds only the session reference, nothing request-scoped. | 5–7h |
| Structured submit errors | `SubmitErrorDetail` carrying `commandStatus`, `commandStatusName`, `retriable`. Map `NegativeResponseException.getCommandStatus()` via jsmpp's `SMPPConstant.STAT_*` (do not hand-transcribe hex from the spec). Retriable: `ESME_RTHROTTLED`, `ESME_RMSGQFUL`, `ESME_RSUBMITFAIL`. Not retriable: `ESME_RINVDSTADR`, `ESME_RINVSRCADR`, `ESME_RINVMSGLEN`, `ESME_RINVBNDSTS`. Distinguish the four non-`NegativeResponse` throws too — `ResponseTimeoutException` is ambiguous (the SMSC may still have accepted it, so a retry risks a duplicate; say so in the docs), `IOException` means the link is gone and a rebind is likely already underway, `PDUException`/`InvalidResponseException` are bugs. Follows Sprint 1's `smpp:Error` native-creator pattern. | 4–6h |
| Multipart send, opt-in | Splitting lives inside `submit`, gated on `OutboundSms.allowSplit` (default `false`), using `LongSMS.splitMessage8Bit`. Over one PDU with the flag off is an error raised *before* anything reaches the wire, so a rejected message is never partially sent. **Opt-in because each part is billed separately** — silent splitting is a silent multiplier on cost, and the flag puts that decision at the call site where a reviewer sees it. **One method rather than `submit`/`submitLong` because message length is often dynamic** (the balance-enquiry reply's length depends on the balances), so a two-method API would force callers to measure and branch before every send. | 5–7h |
| Test-bridge submit support | The test-bridge `MockSmsc` has **no** `onAcceptSubmitSm` at all today. Add submit acceptance with a generated message id, plus bridge methods to await and assert the received PDU (`mockSmscAwaitNextSubmit`) and to force a chosen negative `command_status` for the error-mapping tests. This is the real cost driver of the sprint, exactly as the TLS mock was in Sprint 3. | 6–9h |
| `bal test` integration suite | `submit_test.bal` (round trip; returned id matches the mock's), `submit_encoding_test.bal` (`LATIN1`→0x03, `UCS2`→0x08, right bytes at the mock — mirror the `data_coding_test.bal` matrix), `submit_error_test.bal` (each forced negative status maps to the right detail and `retriable` flag), `submit_bind_type_test.bal` (RECEIVER bind refused), `submit_too_long_test.bal` (oversize with `allowSplit` off is rejected *before* the mock sees anything), `submit_long_test.bal` (`allowSplit` on: N parts, N ids in order, correct UDH), `caller_arity_test.bal` (**the backward-compat guarantee** — a 1-param `onDeliverSm` still dispatches), `submit_rebind_test.bal` (**the cached-session regression** — submit, `sever`, await rebind, submit again). | 12–16h |
| JUnit pure-logic tests | `OutboundSms` → jsmpp-argument mapping, and the `command_status` → `retriable` table. Worth factoring the mapping into a pure function so it is testable without a session, following the `DispatcherTest` precedent from Sprint 0. | 3–4h |
| Docs | Drop the "receive-only trigger" framing from `Module.md` and `Package.md`. Add a **`## Known limitations`** section to both (Package.md is what renders on Central — the page users read before adopting). Update `docs/architecture.md` "Bind modes" and "Service contract" for the transceiver/submit story and the two-arity contract. Per-construct doc comments on `submit`, `OutboundSms.allowSplit`, `Encoding`, and `maxConcurrentDispatch` — a limitation only in Module.md is invisible in the IDE. One tracking issue per accepted limitation, referenced by number from the doc text. | 5–7h |
| Examples | Rewrite `examples/two-way-sms` to actually send its reply — it currently exists to explain that it cannot. Switch the balance-enquiry example (`ramith/smpp-ballerina-example`) to `TRANSCEIVER` + `caller->submit(...)`, closing the full MO → REST → MT → DLR circuit including receipt correlation on the returned id; its mock already pushes a DLR whose `id:0123456789` correlates with nothing. | 4–6h |

**Exit gate:**

1. The full existing suite still green — in particular a service declaring
   `onDeliverSm(smpp:Sms sms)` with no caller parameter dispatches exactly as before. This
   is the release-blocking check; everything else in the sprint is additive.
2. All eight new `bal test` files green, `submit_rebind_test.bal` among them.
3. JUnit green.
4. The balance-enquiry example completes a full MO → REST → MT → DLR round trip against its
   mock, with the DLR correlated to the id returned by `submit`.
5. `Package.md` carries the `## Known limitations` section, and each entry has a tracking
   issue.

### Accepted limitations (must ship documented)

Sprint 8 deliberately leaves these open. Each needs an entry in the `## Known limitations`
section **and** a doc comment on the construct it affects, so a user meets it in the IDE
rather than at runtime.

| # | Limitation | Status |
|---|---|---|
| L1 | **No GSM 7-bit encoding when sending.** Latin-1 (`0x03`) or UCS-2 (`0x08`) only. Receiving GSM-7 still works (Sprint 5's opt-in unpacked decoder). | **Closed, per F3.** An SMSC that mandates `data_coding 0x00` cannot be submitted to. Reopen only if a real carrier forces it — no speculative codec work. |
| L2 | **Splitting is opt-in.** Text over one PDU errors unless `OutboundSms.allowSplit` is set. | By design, so multipart billing is never silent. Document the exact limit per encoding (140 Latin-1 / 70 UCS-2 characters). |
| L3 | **No rate limiting.** Exceeding the carrier's TPS produces `ESME_RTHROTTLED` with `retriable: true`; pacing is the application's job. | Out, per the two rules. Additive later if ever wanted. |
| L4 | **Sending fails while rebinding.** `submit` fails immediately for the whole rebind window — up to 60s with the default `RebindPolicy` — and does **not** queue. | By design. Use `onError` to detect the outage and hold messages yourself. Make the error easy to match on; users will branch on exactly this. |
| L5 | **Address types are named when sending, numeric when receiving.** `"INTERNATIONAL"` outbound vs `sourceAddrTon == 1` in the untyped `Sms.properties` bag. | Deferred. Promoting them to typed fields on `Sms` is breaking — schedule for 2.0.0. |
| L6 | **A submitting handler holds a dispatch permit in SYNC mode.** `submitShortMessage` blocks until `submit_sm_resp`, so a slow SMSC can stall *inbound* dispatch. | Verify under load during this sprint; document in the `maxConcurrentDispatch` field docs, where someone tuning it will look. May need guidance ("raise `maxConcurrentDispatch` when handlers submit") rather than code. |

### Reconciliation notes

- **Sprint size.** At 56–80h this is roughly twice the historical norm (Sprints 0–5 ran
  24–35h each). If a gate is wanted mid-sprint, the natural split is after the first four
  items plus the test bridge and the first four test files — that is a shippable
  single-part `Caller.submit` — with opt-in splitting and the examples as an 8b. Flagged rather than
  pre-split, since the owner asked for splitting inside Sprint 8.
- **One `submit`, not `submit` + `submitLong`.** Two earlier decisions were in tension:
  "reject oversize, return a single `string`" and "include splitting in Sprint 8". First
  reconciled as two methods; revised to one after the deciding case surfaced — **message
  length is frequently dynamic**, so a two-method API forces the caller to measure the text
  and branch at every send site, exactly where the balance-enquiry example lands. A single
  `submit` returning `string[]`, with splitting gated on `allowSplit` (default `false`),
  keeps billing explicit *and* removes the branching. The cost is an array return even for
  the single-part case, judged the lesser evil.
- **Why `Caller` and not `smpp:Client`.** A standalone client with its own bind would need
  its own lifecycle, keepalive, rebind and TLS — a second copy of everything
  `NativeListener` already owns. `Caller` reuses the live transceiver session. The
  standalone client is genuinely needed for MT-only apps and goes to the backlog with its
  prerequisite refactor stated.
- **`TypeOfNumber`/`NumberingPlan` as unions, not enums.** Not stylistic: `UNKNOWN` and
  `NATIONAL` appear in both jsmpp enums, and Ballerina enum members are module-level
  constants, so declaring both as enums fails to compile. Verified against jsmpp 3.0.2.
- **F1/F3 consistency.** Sprint 7 dropped inbound UDH reassembly and packed GSM-7 under the
  two rules. This sprint admits outbound splitting and still refuses GSM-7 encoding. Both
  follow from the same test — jsmpp supports one and not the other — so the rules are being
  applied, not bent.

---

## Deltas to the rest of `sprint-plan.md`

### Add to "Explicit backlog (scoped, not scheduled)"

| Item | Why it's backlog | Rough size |
|---|---|---|
| Standalone `smpp:Client` (transmitter bind, no listener) | Needed for MT-only applications — bulk send with no inbound — which `Caller` cannot serve, since with no inbound message there is no caller. **Prerequisite:** extract bind/rebind/keepalive/stop out of `NativeListener` into a shared connection type first, or the rebind logic exists twice. That refactor is most of the cost. | 4–6 days (32–48h), incl. the refactor |
| Typed address fields on `Sms` (L5) | Promotes `sourceAddrTon`/`destAddrNpi` etc. out of the untyped `properties` map into typed fields shared with the outbound types. Breaking for every published 1.0.x user — 2.0.0 material. | 1–2 days (8–16h) |
| GSM 7-bit packed codec (L1) | Formally closed per F3 and this sprint, not merely unscheduled. Listed only so the decision is discoverable: if a carrier ever mandates `data_coding 0x00`, this is what it would cost. | 2–4 days (16–32h) |

The existing **UDH multipart reassembly** entry should gain a cross-reference: its send-side
twin shipped in Sprint 8, and the asymmetry is a jsmpp-support consequence, not an oversight.

### Add to "Full dependency graph (informal)"

```
Sprint 7 (delivery receipts) ─────────────────────→ Sprint 8 (outbound submit_sm)
    (soft: not a functional dependency, but Sprint 7's receipt parsing only becomes
     useful once submit returns a message_id to correlate against)

Sprint 8 ─────────────────────────────────────────→ backlog: standalone smpp:Client
    (hard: the Client should reuse the session lifecycle Sprint 8 leaves in place,
     after that lifecycle is extracted — do not build a second copy)
```

### Update "Grand total"

Add ~56–80h (roughly 7–10 nominal 8-hour days) for Sprint 8, taking the total to
~231–298 hours. Same framing as before: the exit gate is the definition of done, not the
hour estimate.
