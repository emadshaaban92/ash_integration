# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.0]

### Security

- **The transform sandbox no longer exposes an ambient clock.** `Lua.new/1`
  sandboxes `io`, `file`, `package`, `load`, `require`, `os.execute`, `os.exit`,
  `os.getenv`, `os.remove`, `os.rename` and `os.tmpname`, but left the clock
  readable. The runtime now refuses **reading** a clock, with the line falling
  between the two forms of the same function rather than around it:

  | Call | | Why |
  | --- | --- | --- |
  | `os.time()` | refused | reads the clock |
  | `os.time({year = 2024, …})` | works | converts a table it was handed |
  | `os.date()`, `os.date(fmt)` | refused | formats *now* |
  | `os.date(fmt, t)` | works | formats the instant `t` it was handed |
  | `os.clock()`, `os.time_ms()`, `os.time_us()` | refused | no argument form exists |
  | `os.difftime(a, b)` | works | arithmetic over both arguments |

  The test is on the argument's **value**, in the position the VM consults, not
  on how many arguments were passed: `os.time(nil)`, `os.date(fmt, nil)` and
  `os.date(fmt, "x")` each carry an argument and still read the clock, so all
  three are refused. The allowed forms are pure functions of their arguments and
  reproduce exactly, so `os.date("!%Y-%m-%dT%H:%M:%SZ", event.data.created_at)`
  keeps working — as does the `datetime` host API.
  - **This closes a silent-signature-drift hole.** A signing callback is re-run
    per delivery attempt, and the scheme freezes a send-time `ctx.now` precisely
    so a retry reproduces the same canonical string. A callback reaching for
    `os.time()` instead signed *different bytes on every attempt* — a valid
    signature over the wrong string, i.e. the silent 401 that the signing design
    exists to prevent. The same applies to a transform, whose descriptor is
    snapshotted at dispatch and replayed on reprocess.
  - The library's docs already stated the sandbox had no clock, and `datetime`
    was documented as operating on "a timestamp passed in, never a clock" — the
    behaviour now matches. **A script calling the no-argument forms will now
    park**; pass the instant instead — `ctx.now` (signing), a field on the event
    (transforms), or the argument form of the same call. The refusal message
    names those alternatives.
  - Not covered: `math.random` is also non-deterministic across runs and is left
    available, since it has legitimate uses and no documented promise attached.
    A signing callback must not use it, for the same reason.

- **The default step budget was inert and is re-tuned: `max_steps` now defaults
  to `5_000_000` (was `100_000_000`).** The old value was sized for BEAM
  reductions on the luerl backend. As `lua 1.0` VM instructions the same number
  needs 20s+ of CPU — far beyond the 5s default `timeout_ms` — so at stock
  config the step budget could never fire: every runaway was stopped by the
  coarse wall-clock backstop instead, reporting "timed out" rather than naming
  the budget. The deterministic ceiling this release is built around was
  therefore unreachable unless an operator had lowered `max_steps` by hand.
  - Measured on the `lua 1.0` VM, a tight loop now parks in well under a second
    with `script exceeded its step budget` in `last_error`.
  - Headroom is unchanged in practice: a pass-through transform costs 1
    instruction and building a body from 1000 line items costs ~1000, so the new
    default is still ~5000x the heaviest realistic script.
  - Allocation-heavy loops run far fewer instructions per second, so for those
    the wall-clock or heap ceiling still fires first — an instruction is not a
    fixed amount of work, and no single budget is the first to fire for every
    shape of script.
  - A host that set `:max_steps` keeps its configured value; only the default
    moved. `:max_reductions` is handled separately — see below.

- **The deprecated `:max_reductions` alias is now clamped, because its unit
  changed.** `:max_steps` is new in 0.3.0, so every host upgrading from an
  earlier release configured its CPU ceiling as `:max_reductions`, in BEAM
  reductions. Reading those values as VM instructions reintroduced the
  inert-budget defect above for precisely the population the alias exists to
  serve: a carried-over `max_reductions: 100_000_000` needs 20s+ of CPU, so a
  runaway returned `timed out after 5000ms` at 5001ms instead of
  `exceeded its step budget` at ~500ms.
  - A value **below** the shipped default is still honoured — asking for a
    stricter ceiling than stock is intent that survives the unit change.
  - A value **above** it is capped at the default, which cannot mean "looser than
    stock" in the new unit because in the new unit it means "no ceiling at all".
  - Either case logs a warning at boot naming the value, what it was clamped to,
    and the one-line fix. An explicit `:max_steps` is never clamped. The warning
    reads both keys exactly as the runtime does, so it cannot advise a change
    that would loosen the live ceiling.
  - **A `lua_sandbox` limit that is not a positive integer now falls back to its
    default instead of reaching the runtime**, and is named at boot. This is a
    safety fix, not tidiness: these values are handed to
    `Process.flag(:max_heap_size, %{size: …})` and `Task.yield(task, …)`. A
    non-integer `:timeout_ms` (`"5000"`, or an explicit `nil` — `Keyword.get/3`
    returns a stored `nil` rather than its default) raised `FunctionClauseError`
    inside `Task.yield/2`, **in the caller**, taking down the delivery worker
    rather than parking the delivery; a bad `:max_heap_words` killed the sandbox
    `Task` and was reported as "sandbox crashed or was killed", pointing at the
    script instead of the config. All four limit keys are now handled the same
    way.

- **A transform can no longer `pcall` its way past the step budget and still
  deliver.** The Lua VM raises a CPU-budget breach as an ordinary Lua error, so
  `pcall` catches it — a script could wrap its body in `pcall`, burn its entire
  budget, swallow the error, and go on to return a perfectly well-formed
  descriptor, which was then **delivered**. Transform sources are
  operator-authored but untrusted at runtime, so this mattered: the same source
  that should have parked the delivery shipped a half-computed payload instead.
  - Total CPU was bounded either way (the budget is per top-level evaluation and
    a caught breach is never refunded, so looping over `pcall` bought no extra
    work). What was lost was the stronger property operators rely on: **reaching
    the ceiling parks the delivery**.
  - `Runtime.Lua.Budget` now checks the instruction tally on the way out of a
    *successful* evaluation as well as a failed one. A run that reached its
    ceiling is a resource-limit error whether or not the script noticed, and
    `last_error` says the breach was caught and its result discarded.
  - The check is exact in both directions — the VM raises *at* the ceiling, so a
    run that completes is always strictly under it — and an expensive-but-honest
    script is never mistaken for a swallowed breach.
  - It **fails closed**: if the VM's instruction tally cannot be read (a future
    `lua 1.x` renaming the counters is an ordinary dependency bump, since
    `mix.exs` accepts `~> 1.0`), the evaluation is refused with a message naming
    that cause rather than treated as "no breach" — which would silently reopen
    the hole. A test pins the counters where the VM keeps them, so such a bump
    fails there first.
  - `test/ash_integration/lua_pcall_budget_test.exs` pins both directions.

- **Runaway recursion and single-string allocation bombs are now refused
  outright.** The runtime sets `:max_call_depth` (a fixed 1000 frames) and
  `:max_string_bytes` (a quarter of the configured heap ceiling).
  Previously both were left to the reduction and heap ceilings to catch —
  whichever tripped first, and for a single large string that meant racing the
  GC-time heap check rather than a deterministic refusal.

- **The transform and signing `Task`s now wait exactly `timeout_ms`.** They
  previously waited `timeout_ms + 1_000`, a grace added for an inner `max_time`
  timer that the old luerl backend never actually fires once a step budget is
  set (and that the current VM does not have at all). A subscription configured
  with `timeout_ms: 300` was stopped at ~1300ms while `last_error` reported
  "timed out after 300ms". The outer `Task` is the only wall-clock enforcement
  point, and the timeout an operator is told about is now the one applied.

- **TLS certificate verification is now on by default for Kafka and SMTP
  connections.** Previously a Kafka `:tls` / `:sasl_tls` connection sent
  `ssl: true` to kpro, which maps to `verify_none` (no chain or hostname check),
  and the SMTP adapter passed no `tls_options`, so gen_smtp never verified the
  relay's certificate. Both now verify the certificate **chain and hostname**
  (against the OS trust store) by default.
  - **Upgrade behavior — action may be required.** Existing `:tls`, `:sasl_tls`,
    and TLS-using SMTP connections that point at an endpoint with a **self-signed
    or otherwise invalid certificate will start failing to connect** after this
    upgrade, because verification is now enforced. Operators of such internal
    endpoints must set **`verify: :verify_none` on those specific connections**
    (Kafka `security` variant or SMTP `adapter`) to restore the previous
    behavior, or trust the endpoint's private CA via `cacert_pem`. The opt-out is
    per-connection and stored/visible — there is deliberately **no global flag**
    to disable verification everywhere.
  - New per-connection fields: `verify` (`:verify_peer` default | `:verify_none`),
    `cacert_pem`, and `sni` (handshake server-name override) on Kafka
    `:tls`/`:sasl_tls` and SMTP. `cacert_pem` is an **inline
    PEM certificate** stored on the connection record (so a connection is
    self-contained and works across a multi-node cluster with no side-channel
    file); when set it **augments** the OS trust store rather than replacing it.
    An undecodable value is rejected at save time with a field error (and, as a
    delivery-time backstop, classified as a non-retryable transport error).
  - SMTP `tls: :if_available` is unchanged (internal plaintext relays still work),
    but a delivery using it against a non-internal relay now logs a one-time
    warning: STARTTLS can be stripped by an active attacker, so `tls: :always` is
    recommended for internet-facing relays.

- **The SSRF egress guard now covers the IPv6 ranges it missed.** An IPv6 address
  that embeds an IPv4 one was checked against the IPv4 rules only in its
  `::ffff:a.b.c.d` form. The NAT64 (`64:ff9b::/96`), 6to4 (`2002::/16`),
  IPv4-translated (`::ffff:0:0:0/96`) and IPv4-compatible (`::/96`) forms are now
  checked too, so
  `http://[64:ff9b::a9fe:a9fe]/` no longer reaches the metadata endpoint on a NAT64
  network. Multicast, documentation, site-local, discard-only, Teredo and local-use
  NAT64 addresses are now blocked, matching the IPv4 list.

- **Reflected secrets rendered as a JSON list or a Ruby hash are now masked.** An
  echo endpoint that returns headers as `"Authorization":["Bearer …"]` (Go's
  `http.Header`) or `"Authorization"=>"Bearer …"` (Ruby's `Hash#inspect`) had our
  secret stored in the delivery log.

- **Hardened the auth/secrets layer.** A pass over the outbound auth, signing, and
  OAuth2 code closed several holes:
  - `req_options` / `oauth2_req_options` can no longer override the transport's
    pinned `redirect: false` / `retry: false`. Both are appended after the pinned
    values and `Req` is last-wins, so `redirect: true` previously re-enabled
    redirect following and let a 3xx bypass the egress IP pin (SSRF) — on both the
    delivery request and the token-endpoint request. Those two keys are now stripped
    from operator `req_options` (with a warning).
  - A secret argument provided as an explicit `nil`, empty string, or whitespace-only
    string is rejected at save time instead of saving a credential with no ciphertext
    (which sent an empty credential, e.g. a bare `"Bearer "`).
  - The api-key and stripe-signing `header_name` are validated at save time and
    rejected if they contain a control character (CR/LF/DEL), matching the guard the
    `custom` signing scheme already applies — a CRLF would split the request and
    crash-loop the delivery outside the failure taxonomy.
  - The OAuth2 token cache no longer lets a timed-out single-flight waiter pick up a
    stale reply on a later fetch, and deregisters the waiter on timeout so the
    leader's late reply doesn't linger as unexpected-message noise.
  - Reserved OAuth2 token-request params (`grant_type`, `scope`, `audience`,
    `client_id`, `client_secret`) smuggled in via `extra_params` are dropped so the
    grant is never sent with duplicate form fields.

### Changed

- **BREAKING (hosts): the injected creation timestamp is now `inserted_at`, not
  `created_at`.** Every extension (Connection, Subscription, Event, EventDelivery,
  delivery Log) now adds `create_timestamp :inserted_at` — the name Ash's
  `timestamps()` defines, and the one AshQuick now uses — so the integration
  tables no longer stand out as the only `created_at` tables in a host app.
  `updated_at` was already Ash's name and is unchanged. Every internal read
  follows the rename: the delivery Log's `[:inserted_at]` and
  `[:connection_id, :event_key, :inserted_at]` indexes, the Event's
  `idx_events_retention` index, the `oldest_parked_at` aggregates, the dispatch
  and delivery age sweeps, retention, the relay's `duration_ms`, and the
  dashboard LiveViews.
  - **Migrating a host.** Run `mix ash.codegen <name>`. It asks, once per table,
    whether `created_at` is being renamed to `inserted_at`
    (`Are you renaming outbound_events.created_at to outbound_events.inserted_at? [Yn]`).
    **Answer yes to every one.** Answering no generates a drop of `created_at`
    and an add of `inserted_at`: every existing row loses its creation time, and
    retention, age sweeps and parked-health all read the new, wrong value. The
    generated migration's "destructive operations" warning is about the three
    indexes it drops and recreates under their new names (the Log's two and
    `idx_events_retention`); the column renames keep their data. On a large
    delivery-log table, rebuilding those indexes takes a lock for the duration —
    hand-editing them into `ALTER INDEX … RENAME` is an option if that matters.
  - **Hosts that call `timestamps()`** on an integration resource now keep their
    own `inserted_at`/`updated_at` and get no extra column. Previously such a
    resource got a second creation timestamp, `created_at`, next to its
    `inserted_at`; that column is now simply no longer added (`mix ash.codegen`
    will offer to drop it — here a drop is the intended outcome). A host that
    declared its own `created_at` should rename it to `inserted_at`: the library
    reads `inserted_at` by name.
  - **Not changed: the transform and wire contract.** The envelope handed to Lua
    transforms still exposes `event.created_at`, now filled from the Event's
    `inserted_at`, so stored `transform_source` and downstream consumers keep
    working unchanged, and the Kafka record `ts` still defaults to the same
    instant.
- **Dependencies refreshed for both the library and the example app.** `ash`
  moves to `3.33.1`, which clears the advisories Hex reported against `3.32.0`
  (`Ash.Type.CiString` / `Ash.Type.Decimal` / `Ash.Type.String` constraint
  handling, `parent(...)` filter scoping, `Ash.Type.Union` tag dumping,
  `Ash.Vector` dimension headers, `Ash.Type.UUIDv7` validation) and against
  `3.32.3` (grapheme-counted string length; `3.33` requires every app to set
  `config :ash, :default_string_length_count` — this repo's suite and the example
  app set `:codepoints`). Alongside it `mint 1.10.0` clears two Mint DoS
  advisories (quadratic chunk-size parsing, unbounded status-line and
  chunk-extension buffering) and `igniter 0.8.4` a terminal-escape-injection
  advisory; `mix deps.audit` and `mix hex.audit` are clean.
  Also bumped:
  `ash_postgres 2.13.1`, `ash_sql 0.7.3`, `ash_cloak 0.4.0`, `ash_phoenix 2.3.25`,
  `phoenix 1.8.13`, `phoenix_live_view 1.2.11`, `req 0.7.4`, `brod 4.6.3`,
  `swoosh 1.28.0`, `tidewave 0.9.0`, `ex_doc 0.40.4`, `usage_rules 1.2.8`,
  `ranch 2.3.0`, `spitfire 0.4.1`, plus the example's
  `ash_authentication 4.14.2`, `ash_authentication_phoenix 2.17.3`,
  `phoenix_live_dashboard 0.9.1`, `telemetry_metrics 1.2.0` and `mimic 2.4.0`.
  `lua` moved to `1.0.2` (see the `lua ~> 1.0` entry below), and `luerl` was
  dropped. The example keeps `dns_cluster 0.2.0`: the newer release is outside
  the requirement it declares.

- **A bad `lua_sandbox` resource limit is no longer reported as a bad host-API
  config.** `Lua.new/1` validates the ceilings derived from `Limits`, so e.g.
  `max_steps: 0` raises `ArgumentError` — the same exception a non-`Lua.API`
  entry in `:apis` raises. Both were caught by one rescue, so an invalid *limit*
  came back as "could not load the configured Lua host APIs", pointing an
  operator at a setting they had not touched. State building and API loading are
  now rescued separately and each names its own setting.

- **BREAKING: the Lua transform runtime now requires `lua ~> 1.0`; support for
  `lua 0.4` (the luerl-backed release) is removed.** `mix.exs` previously
  accepted `~> 0.4 or ~> 1.0` and selected a backend at compile time. Hosts must
  upgrade `lua` to `1.0` or later.
  - **Why.** `lua 1.0` ships its own Elixir Lua 5.3 VM and is the better sandbox
    on every axis that matters here: it can express `:max_call_depth` and
    `:max_string_bytes` (which `0.4` cannot), and because it evaluates in the
    calling process, brutal-killing the transform `Task` actually kills the
    evaluator — closing a `0.4` hazard where a **blocking** host function leaked
    one unlinked luerl runner per delivery, for as long as it blocked. The one
    property `0.4` enforced more strictly, an uncatchable CPU ceiling, is now
    enforced explicitly on `1.0` (see Security).
  - **`:luerl` is no longer a dependency**, optional or otherwise, and the
    `MIX_LOCKFILE`/`mix.lock.lua1` dual-lockfile scheme and the `lua` dimension
    of the CI matrix are gone with it.
  - `Runtime.Lua.Compat` — the compile-time version shim — is replaced by
    `Runtime.Lua.Budget`, which owns the sandbox's CPU, call-depth and
    string-size ceilings and the classification of a budget breach.
  - **Script-visible: numbers now follow Lua 5.3 semantics.** luerl had only
    floats, so `100` reached a script as `100.0` and large integers lost
    precision. Integers are now integers (`100` stringifies as `"100"`, exact to
    64 bits), and `/` always produces a float (`100 / 2` stringifies as
    `"50.0"`; use `//` for integer division). **A custom signing source is the
    place to check**: a Model-2 callback that builds its canonical string from
    `ctx.data` — or that worked around the old float coercion by stripping a
    trailing `.0` — can now sign a *different* string and produce a valid
    signature over the wrong bytes, i.e. a silent 401. See
    `design/configurable-signing.md` §5.
  - **The `lua_sandbox` CPU-budget option is `:max_steps`** (the runtime-neutral
    `Limits` vocabulary). `:max_reductions` named the flag the luerl backend
    used; it is still honoured as a deprecated alias, but its unit changed with
    the backend, so a carried-over value above the shipped default is clamped to
    that default rather than used as written — see the `:max_reductions` entry
    above.

- **Dispatch now uses an age-based terminal model, not an attempt ceiling.** An
  undispatched `Event` no longer becomes poison after `max_attempts` claims; instead
  `Event.dispatch_attempts` is an honest, monotonic counter that never gates the
  claim, and terminal-ness lives in a new `dispatch_terminal_reason` field
  (`:expired`), set **only** by an opt-in age sweep. This fixes the failure mode
  where the attempt ceiling counted infra flakiness — with `max_attempts: 20` and a
  60s lease, ~20 minutes of degraded-DB operation could poison the entire outbox
  backlog, each event then needing a manual `:reset_dispatch`. With the new default
  (`max_dispatch_age_ms: nil`, never expire), a transient infra failure can never
  make a row terminal — it is simply re-emitted, one row per lane, until it succeeds.
  See `design/dispatch-terminal-model.md`.
  - **Config:** the `dispatch: [max_attempts: 20]` knob is **removed**, replaced by
    `dispatch: [max_dispatch_age_ms: nil]` (opt-in; mirrors delivery's
    `max_delivery_age_ms`).
  - **Schema:** new nullable `dispatch_terminal_reason` column on the Event resource
    (migration `add_dispatch_terminal_reason`).
  - **Telemetry:** `[:ash_integration, :dispatch, :poison]` is **removed**, replaced
    by `[:ash_integration, :dispatch, :expired]` (`%{count}`), emitted by the sweep.
  - **Behavior:** `:reset_dispatch` now clears `dispatch_terminal_reason` and no
    longer zeroes `dispatch_attempts` (the counter stays honest). New
    `Dispatcher.reset_terminal/0` bulk-clears every stuck event in one call. The
    opt-in age sweep runs on the `Retention` GenServer's periodic tick.

- **The dispatch ack now records `dispatch_error`s in bulk.** On a failed dispatch
  the acknowledger called `record_dispatch_errors/1`, which did a sequential
  `Ash.get` + `Ash.update` per failed event — so a whole-batch infra failure over a
  `batch_size`-of-N batch cost ~2·N queries in the ack path. It now writes the failed
  events with `Ash.bulk_update` grouped by the resolved reason, so a batch that fails
  with a shared reason collapses to a single `UPDATE`. The failed path is now
  visibility-only (it records the raw `dispatch_error` and nothing else — no terminal
  verdict, since dispatch has no attempt ceiling); `dispatched_at` is still never
  stamped, and the `mark_dispatched` host seam is still the write path.

- **OAuth2 `:basic` token-endpoint auth now form-urlencodes the client id and
  secret** before Base64-encoding them into the `Authorization` header, per RFC 6749
  §2.3.1. **Behavior change:** a `client_id`/`client_secret` containing `:`, `%`, `+`,
  or a space now encodes differently on the wire (correctly). A credential with no
  such characters is unaffected; only a lenient IdP that accepted the previous
  raw-joined form for a special-character secret will see the encoded form instead.


- **BREAKING: reworked the delivery retry / backoff / terminal model** (see
  [`design/delivery-retry-model.md`](design/delivery-retry-model.md)). Timing, attempt
  count, and terminal-ness are now three independent facts, and a new `:failed` state
  holds a lane while a delivery waits or is terminal:
  - `EventDelivery` gains a `:failed` state and a `terminal_reason` column
    (`:permanent` | `:expired`); the lane uniqueness index widens to
    `WHERE state IN ('scheduled','failed')`, so ordering stays a hard DB invariant.
    `:scheduled` now means strictly "in flight now".
  - `attempts` is an honest, **monotonic** count — never forced or reset, and **no
    longer an attempt ceiling**. A retryable failure retries indefinitely, paced by
    `next_attempt_at` backoff and bounded by suspension + the recovery probe. The
    per-row **poison ceiling is removed** (`delivery: [max_attempts: …]` is gone);
    this also eliminates false-poisoning of a slow-but-fine target by lease expiry.
  - The relay is now a dumb executor with two outcomes — deliver, or `:record_failure`
    (`:scheduled → :failed`, stamping `next_attempt_at` **or** `terminal_reason`). All
    retry/terminal/ordering decisions move to the scheduler's promotion.
  - `HTTP 408`/`429` are classified `retryable: true` (transient), so a rate-limit or
    timeout is retried rather than taken terminal. A non-retryable response (a
    deterministic 4xx/3xx) is terminal on the first occurrence (`:permanent`), logged
    with a non-scope `failure_class: :permanent` so one bad payload never suspends a
    healthy subscription.
  - **Config:** `delivery: [max_attempts: …]` is removed; `delivery:
    [max_delivery_age_ms: nil]` is added (opt-in age-based give-up, `nil` = never).
  - **Telemetry:** `[:ash_integration, :delivery, :poison]` is replaced by
    `[:ash_integration, :delivery, :terminal]` (with `terminal_reason`) and
    `[:ash_integration, :delivery, :expired]`.
  - Automatic park-on-suspend is removed: a suspended entity's waiting deliveries
    already sit in `:failed`, and the scheduler simply stops promoting it.
  - A retryable rejection's `Retry-After` header (integer-seconds form) is honored:
    the server's own pacing overrides the exponential backoff, clamped to
    `backoff_max_ms` so a hostile/buggy header can't park a lane indefinitely.
  - **UPGRADE WARNING — pre-existing `:scheduled` rows are NOT migrated.** The old
    claim gated on `attempts < max_attempts` and `next_attempt_at <= now()`; the new
    claim has neither gate (a `:scheduled` row is by construction in flight now —
    but only for rows produced under the new model). On deploy, any **old poisoned
    rows** (left `:scheduled` at/over the removed ceiling) become instantly
    claimable and WILL be retried — a one-time burst against every
    historically-poisoned target (deterministic 4xx go `terminal_reason:
    :permanent` after one attempt; retryable ones re-enter backoff) — and any old
    **in-backoff `:scheduled` rows** get one immediate early attempt before their
    cursor is re-stamped. If that burst is unacceptable (e.g. a large poisoned
    backlog against rate-limited or long-dead targets), triage those rows **before
    deploying**: `cancel` the ones you want skipped, or move them out of
    `:scheduled` yourself — the library deliberately does not guess for you.

- **BREAKING: configurable request signing.** The implicit "secret present ⇒ sign"
  switch and the single hardcoded Stripe-style signer are replaced by an explicit
  `signing` **union** on the transport config (`HttpConfig` and `KafkaConfig`
  alike), mirroring the `auth` union — the variant *is* the choice
  (see `design/configurable-signing.md`):
  - **`none`** (default) — unsigned; carries no secret field, so "a secret with no
    scheme" is unrepresentable.
  - **`stripe`** — the previous scheme as a native built-in (`t=<ts>,v1=<hex>`
    HMAC-SHA256 over `"<unix_seconds>.<body>"`), with a configurable `header_name`
    defaulting to `stripe-signature` (lowercased on the wire).
  - **`custom`** — a staged Lua signing behaviour (`content` / `string_to_sign` /
    `headers` / `body` / `url` callbacks) for novel schemes; the library applies
    the crypto between the pure callbacks, so the secret never enters the sandbox.
    `algorithm` (`sha256`/`sha1`/`sha512`) and `encoding` (`hex`/`base64`/
    `base64url`) are allowlisted config.
  - The old `signing_secret` attribute is **gone** from both transport configs.
    Existing connections load as `signing: none` (i.e. previously-signing
    connections become unsigned) — re-create the scheme as
    `signing: %{type: "stripe", secret: …, header_name: "x-signature"}` (HTTP) or
    `header_name: "signature"` (Kafka) to keep the previous wire contract, or
    accept the new `stripe-signature` default.
  - Script-built signing headers and URLs pass the same trust-boundary guards as
    transform output (string/number/boolean header values only; control characters
    rejected); a `url` placement callback on the Kafka transport is rejected as a
    config error rather than silently ignored.

### Removed

- The `[:ash_integration, :signing, :blank_secret]` telemetry event. A blank
  secret is now rejected at save by the `stripe`/`custom` variants (and `none`
  carries no secret), so the "delivery went out unsigned because the secret was
  blank" condition no longer exists.

### Added

- **Human-readable `connection_name` / `subscription_name` in the outbound health
  telemetry.** Every event that identified a route only by UUID now also carries
  the readable name, so a backend that cannot join back to Postgres — Loki
  structured metadata, a Grafana panel, Sentry tags — can label the route without
  a lookup. This matters most where the ids are unstable: a reseeded environment
  mints fresh UUIDs, so a static id→name map goes stale while the name does not.
  Affected events: `[:ash_integration, :delivery, :parked]` (both emitters),
  `[:ash_integration, :delivery, :delivered]`,
  `[:ash_integration, :delivery, :terminal]`,
  `[:ash_integration, :connection, :suspended]`, and
  `[:ash_integration, :subscription, :suspended]` (both the derived-health
  transition and the opt-in parked-suspend).

  No event costs a query for its name. Each emit site reads a record the pipeline
  already holds — the delivery relay's claim-time `[:connection, :subscription]`
  load, the loaded subscription the dispatch specs were built from, the record a
  suspension's own filtered update returned — and the dispatch park carries the
  names on the spec precisely because the rows that come back out of the bulk
  insert have no associations loaded. The one place a name is deliberately absent
  is `connection_name` on `[:ash_integration, :subscription, :suspended]`: that
  path holds the subscription only, and loading its connection to label the event
  would be exactly the extra query this avoids.

  `connection_name` is always populated (the `AshIntegration.Connection` extension
  adds `name` `allow_nil?: false`). **`subscription_name` is `nil` unless your
  Subscription resource declares its own `name` attribute** —
  `AshIntegration.Outbound.Delivery.Subscription` adds no `name` of its own (a
  subscription is labelled by its connection plus event type), and the extension
  leaves a `name` you declare yourself intact.

- **Host APIs in the Lua sandbox**, with a built-in `datetime`. A transform (and a
  custom signing script) can now render a timestamp in any timezone, so *which*
  zone to use stays the per-subscription decision it is — the previous workaround
  was baking a pre-converted string into the canonical event data at the producer,
  which took that choice from every other consumer of the same event.

  ```lua
  datetime.to_zone(iso8601, tz)       -- ISO-8601 re-rendered with that zone's offset
  datetime.format(iso8601, tz, fmt)   -- Calendar.strftime-style formatting, in that zone
  ```

  Zones resolve through the **host app's** configured
  `Calendar.TimeZoneDatabase` (`config :elixir, :time_zone_database, …`) — the
  library adds no `tz`/`tzdata` dependency, so that choice stays with the host. No
  configured database, an unknown zone, an unparseable timestamp (including one
  with no UTC offset), or a bad format directive **raises**, parking the delivery
  with the reason rather than putting a silently-wrong timestamp on a wire. The
  API is not a clock: it converts a timestamp the script already holds, so
  transforms stay deterministic across `reprocess`.

  A host app can register its own API modules (anything that does `use Lua.API`):

  ```elixir
  config :ash_integration,
    lua_sandbox: [apis: [MyApp.Integration.LuaAPI]]
  ```

  Registered APIs must be **pure computation** — no I/O, no network, no
  filesystem. A CPU-bound host call runs inside the script's existing
  reduction/heap budgets; a **blocking** one escapes both (luerl's reduction
  watchdog polls a counter a descheduled process never advances, so neither the
  reduction budget nor the wall-clock limit fires) and outlives the outer `Task`
  kill, leaking a runner process per delivery — which is what the purity rule
  protects. Each execution builds a fresh sandbox state, so a script that shadows
  an API global affects only its own run. An `:apis` entry that isn't a `Lua.API`
  module is warned about at boot and then parks **every** transform and signing
  run on the node — APIs load into the state before the author's script does, so
  a script that touches none of them fails too. Built-ins load first and a scope
  collision **replaces the earlier module entirely** (`Lua.load_api/2` resets the
  scope table rather than merging) — both when a host scope claims a built-in's
  and when two host entries claim each other's, in which case `:apis` order
  decides and the last one wins. The same boot check flags both, naming the
  functions that disappear. A host API that raises surfaces its **message** in
  `last_error` (in transforms and signing callbacks alike), whatever exception
  type it raises — not an `inspect`ed exception struct.
- Telemetry for three outbound state changes that were previously uninstrumented,
  each emitted at the site where the state changes (a reprocess re-park re-emits;
  a cancelled/suppressed delivery never emits `:delivered`):
  - `[:ash_integration, :delivery, :parked]` — a build failure (`failure_kind`
    `:transform`/`:project`), at dispatch and on a reprocess re-park.
  - `[:ash_integration, :connection|:subscription, :suspended]` and the inverse
    `:unsuspended`/`:resumed`.
  - `[:ash_integration, :delivery, :delivered]` — a successful send, with
    `attempts` and source-change → ack `duration_ms`.
- `AshIntegration.Telemetry` (events reference + `events/0`) and an
  [Observability guide](guides/observability.md) enumerating every event.
- **A standing parked-health dimension** so a chronically-parked subscription or
  connection finally surfaces as non-healthy instead of reading green. Park stays a
  recoverable build failure (a broken transform/`project`) — its semantics, and the
  transport/response `consecutive_failures` suspension, are unchanged — but it is no
  longer invisible:
  - New `parked_count` (count of `:parked` deliveries) and `oldest_parked_at` (their
    min creation timestamp) aggregates on both the subscription and connection resources,
    filtered to `state == :parked`. Query-time (no migration), added-if-not-exists
    so hosts can override. The connection's span all its subscriptions.
  - A derived health status (`:healthy | :degraded | :parked`) via
    `AshIntegration.Outbound.Delivery.ParkedHealth.status/1`, configurable with
    `parked_health_threshold` (default `10`): zero parked is healthy, a backlog
    below the threshold is degraded, at/above is parked.
  - The dashboard gains a standing **"Parked"** stat (next to "Suppressed (24h)");
    the subscription/connection index + detail pages show the parked count and a
    degraded/parked badge. Load failures surface (they are not swallowed; cf. #14).
    The real-time signal is the `[:ash_integration, :delivery, :parked]` telemetry
    above; these aggregates are the standing/queryable one.
  - **Opt-in parked-suspend (default OFF):** with
    `config :ash_integration, parked_suspension: [enabled?: true, count_threshold: 50]`,
    a subscription whose standing parked backlog crosses the threshold is
    auto-suspended — a *distinct* suspension that is reprocess- + `unsuspend`-
    resumable and **never** bumps `consecutive_failures` (so it is never conflated
    with the failure-counter suspend). Off by default: a parked head already blocks
    only its own lane, so the conservative default is visible/alertable with no
    auto-halt. When it fires it reuses the `[:ash_integration, :subscription,
    :suspended]` event with `failure_class: "parked"` (and `parked_count` in
    measurements), so a suspension monitor catches the opt-in halt.

### Fixed

- **One subscription's transform can no longer stop an event for all of them.** A
  transform could return a value the delivery row can't hold: a string cut inside a
  character (`string.sub` on any non-ASCII name), a NUL byte, a function, a table that
  contains itself, or a boolean table key. The insert then failed, which rolled back the
  event's whole fan-out, so no subscription received it and it was retried forever. An
  `error(...)` message with such bytes did the same. These now park only the delivery
  concerned, and the message names the field.
- **A transform result no longer changes silently on the way out.** A table mixing list
  items and named fields (`{1, 2, x = 3}`) could lose its field names (`[1, 2, 3]`); it
  is now an object with every entry. A table keyed by id (`{[1042] = "a"}`) was sent as a
  list without the ids; it is now an object too, unless its keys look like a list with a
  few gaps. A `0/0` was delivered as the string `"nan"`, and `1/0` as a very large
  number; both now park.
- **Saving a script the Lua parser crashes on (`function f nil`) no longer raises.** It
  is reported as a script that does not parse.

- **A response body Postgres can't store no longer makes a delivery repeat
  forever.** Response bodies were capped by bytes, so text in a multi-byte script
  could be cut inside a character; Latin-1 text, binary data and NUL bytes were
  stored as received. Postgres rejects all of these, so the write recording the
  outcome failed, the row stayed `:scheduled`, and the target received the same
  event again on every lease expiry. Any non-ASCII response over 4 KB could trigger
  it. Bodies and error strings are now cut on a character boundary, and bytes that
  can't be stored are replaced with `U+FFFD`.

- **The default sort on every injected browse action is no longer silently
  dropped.** The `:index`, `:for_subscription`, and `:parked` read actions
  injected by the Connection / Event / EventDelivery / Log / Subscription
  transformers declared `sort: [id: :desc]` (`[id: :asc]` for `:parked`) as a
  *flat* keyword list on `Ash.Resource.Preparation.Build`. That builtin reads
  `opts[:options]`, so the sort was discarded with no error and no warning, and
  every one of those actions returned rows in arbitrary order. Because `:index`
  and `:for_subscription` are keyset/offset paginated, this was more than a
  display bug: paging an unordered query can repeat or skip rows, so the
  delivery / log / event browsers could lose rows between pages, and a
  subscription's "Recent deliveries" pane could omit the newest delivery
  entirely. All eight sites now build the preparation with
  `Ash.Resource.Preparation.Builtins.build/1`, which nests the options
  correctly. `:parked` remains ascending (oldest-first replay) by design.

- **The subscription list on a connection is ordered.** Subscription's injected
  `:for_connection` read declared no sort at all, so the subscriptions pane on
  `/integrations/connections/:id` rendered them in whatever order Postgres
  returned. It now sorts `id: :desc` like the other injected browse actions.

- **SMTP STARTTLS with `verify: :verify_peer` (the default) no longer fails the
  handshake with `bad_certificate`.** gen_smtp upgrades a plaintext connection by
  calling `ssl:connect/3` on the existing socket without setting
  `server_name_indication`, so verify_peer + the HTTPS hostname match_fun had no
  reference hostname and rejected an otherwise-valid certificate (surfaced as
  `SMTP rejected: :tls_failed`). The SMTP relay host is now passed through as the
  default SNI, so the upgrade verifies. `verify: :verify_none` still bypasses it,
  and an explicit `sni` still wins.

- **Dispatch/capture correctness fixes.**
  - Dispatch now fans a whole claimed batch out in a **single transaction**
    regardless of `dispatch: [batch_size: N]` (previously Ash's default 100-row
    chunking split a larger batch across transactions, and a partial commit could
    re-dispatch already-committed events). The `batch_size` knob is therefore also
    the dispatch transaction size — see its docs.
  - The `:dispatch` update carries a `dispatched_at IS NULL` fence, so a lease-expiry
    re-claim can't double-dispatch an event (no duplicate deliveries, no misleading
    `dispatch_error`).
  - `EventDelivery`'s `:reprocess` is now guarded to `state in [:pending, :parked,
    :failed]`, so reprocessing an in-flight `:scheduled` row (duplicate delivery) or a
    settled `:delivered`/`:suppressed`/`:cancelled` row (resurrecting final/superseded
    state) is a no-op.
  - `capture_isolation? true` now isolates a producer `throw`/`exit`, not just a
    raise, so those failure modes no longer roll back the host's business action.
  - A non-map `project/3` return now fails closed (parks all candidates) instead of
    crashing the dispatch processor.

- **Upgrade note — host-overridden Event/EventDelivery code interfaces.** The
  injected code-interface set is now applied **per name**: a host that defines one
  interface entry (e.g. `define :create`) keeps it and still receives the *rest* of
  the library's interfaces. Previously any host-defined `:create` interface suppressed
  the **entire** injected set. A host that relied on that as an opt-out (e.g. to keep
  `destroy`/`cancel` off its public interface) will see those functions reappear after
  this upgrade, with no compile error — remove them explicitly if that is not wanted.
  The same applies to the injected `defaults` (`:read`/`:destroy`), which are now
  skipped per action name so a host's explicit `read :read`/`destroy :destroy` no
  longer collides.

## [0.2.0]

### Changed

- **BREAKING:** The transform is now a **function the source exposes**, not an
  imperative chunk that mutates a global `result`:

      function transform(event, defaults)
        defaults.headers["x-thing"] = event.id
        return defaults              -- return nil to skip
      end

  The runtime calls `transform(event, defaults)` and uses its **return value**.
  This replaces the old "mutate the pre-seeded `result` global" contract — it
  makes `event`/`defaults` explicit parameters, drops the magic global, and maps
  directly onto a WASM guest's exported `transform`, so the runtime seam finally
  fits functional languages, not just Lua's imperative idiom. A source exposing
  no `transform` is a no-op (the pre-seeded `defaults` pass through); returning
  `nil` skips. **Every existing transform must be rewritten** from
  `result.x = …` / `result = nil` to a `transform/2` function that returns the
  descriptor (or `nil`).
- **BREAKING:** Renamed the subscription's `transform_script` attribute to
  `transform_source`. The stored transform is runtime-neutral — Lua source today,
  a WASM guest's module tomorrow — so "script" no longer fits; the name also
  matches the runtime behaviour's `source()` type. Host-app code, forms, or
  queries referencing `transform_script` must switch to `transform_source`. Ships
  a reversible column-rename migration (no data loss).
- Moved the transform-execution modules under a single `Delivery.Transform.*`
  namespace — `Transform.Runtime` (the runtime-neutral behaviour),
  `Transform.Runtime.Lua` (was `LuaSandbox`), `Transform.Limits`, and
  `Transform.Preview` (was `TransformTest`). This frees `Transformer` for its only
  other meaning in this codebase (a `Spark.Dsl.Transformer`). Host apps that
  referenced these modules by name must update the aliases.
- **BREAKING:** Renamed the `:events` relationship to `:deliveries` on both the
  connection and subscription resources. The relationship's destination is the
  `EventDelivery` resource (the per-subscription delivery state machine), not the
  immutable `Event` outbox, so the previous name collided with the genuine
  "Events" concept and the dashboard's "Deliveries" nav. Host apps loading or
  filtering `connection.events` / `subscription.events` must switch to
  `connection.deliveries` / `subscription.deliveries`.

### Added

- Save-time validation of a subscription's `transform_source`, so a broken
  transform is rejected when saved rather than parking every delivery at
  dispatch. Two layers, both only when the source is changing: a static
  parse/size check via the runtime (`Transform.Runtime.validate/2`), then a
  **smoke run** of the script against the producer's `example/1` — exactly as
  dispatch pre-seeds it — that catches the syntactically-valid-but-unrunnable
  class (denied `io`/`os`, `nil`-index, a typo that runs, a non-table result).
  The smoke layer stops before the wire descriptor and the SSRF egress policy
  (dispatch-time concerns) and no-ops when the producer declares no `example/1`.
- A `transform_runtime` attribute on the subscription (atom, default `:lua`),
  selecting the language that interprets `transform_source` per route. Its
  `one_of` constraint is derived from the runtime registry
  (`Transform.Runtime.runtimes/0`), so the persistable set can't drift from the
  dispatchable set. Adding a second runtime is an additive change (a `one_of`
  member + a behaviour impl). Requires a migration (adds a non-null
  `transform_runtime` column defaulting to `"lua"`).
- A `delivered_at` (`:utc_datetime_usec`) attribute on the `EventDelivery`
  resource, stamped once when the `:deliver` action marks a row `:delivered`. It
  records the delivery moment explicitly rather than overloading `updated_at`, so
  "when was this delivered" stays correct even if a delivered row is later
  touched by another update. Requires a migration (adds a nullable column).
- A `last_delivered_at` aggregate on the subscription resource: the `:max` of the
  delivery's `:delivered_at` over `:deliveries` (the timestamp of the
  subscription's most recent successful delivery). Added added-if-not-exists so
  host apps can override it.

### Fixed

- `/integrations/subscriptions` rendered the empty state even when subscriptions
  existed: the index loaded a `last_delivered_at` field that was never defined,
  the read failed, and the error was swallowed into an empty list. The aggregate
  now exists and the load succeeds.
- Outbound LiveViews (subscriptions, connections, deliveries, events, logs) no
  longer swallow load failures into an empty table that looks identical to "no
  results." A genuine load failure (a bug in this library or the host) now
  crashes loudly with a real stacktrace instead of being hidden, while a
  *forbidden* read degrades to the empty state — a host tightening its policies
  hides the list rather than crashing the page.
