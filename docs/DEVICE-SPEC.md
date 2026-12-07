# Soot — Device-Side Libraries

**Status:** `soot_device_protocol` (§5) and `soot_device` (§6) are
implemented and on `main` in their own repositories; their READMEs and
moduledocs are authoritative for exact option names. `soot_device_test`
(§7) was never built as a package: its fixtures ship inside
`soot_device_protocol` as `SootDeviceProtocol.Test.*`. A
`soot_device_nerves` shim (§8, phase D5) is planned. Sections that
differ from this summary carry their own status line.
**Audience:** Device library implementers (Elixir / Nerves)
**Companion:** `SPEC.md` (backend v0.1, shipped) and `SPEC-2.md`
(backend v0.2, planned). The device side consumes the contract bundle
that `soot_contracts` already produces; nothing in this spec requires
additional backend surface.

## 1. Purpose

The framework's device side: the Elixir/Nerves code that runs on a
device and honors the protocol contract published by the backend. The
goals are the same as the backend's:

1. **Lean by default.** A device needing only telemetry + shadow runs
   on a small Nerves target with one MQTT connection and HTTPS
   uploads to the ingest endpoint. The default dependency set is pure
   Elixir: no NIF is added to the firmware.
2. **The contract bundle is the source of truth.** Nothing in the
   device library hardcodes topic shapes, schema descriptors, or
   trust material; everything flows from a fetched and verified
   bundle.
3. **The imperative layer is the implementation.** A DSL surface
   exists (§5.2) but it expands into calls into the imperative layer;
   neither is a "lower-level alternative" to the other.
4. **Non-Elixir runtimes consume the same contract.** A C / Rust /
   embedded runtime that honors the same five behaviors (§3) is a
   first-class citizen; the Elixir libraries are a particularly
   convenient implementation, not the only legitimate one.

This spec covers the Elixir / Nerves implementation in detail.
Non-Elixir runtimes are sketched at the protocol level only.

## 2. Principles

1. **Match the backend's contract exactly.** Topic patterns, payload
   formats, sequence semantics, fingerprint negotiation: byte-for-byte
   identical to what the backend declared. Discrepancies are bugs in
   this library, never in the contract.
2. **One process per concern.** MQTT client, shadow sync, command
   dispatcher, telemetry pipeline, and contract refresh are separate
   supervised processes. They communicate through documented APIs,
   not shared state.
3. **Fail loudly on protocol mismatch.** A device that gets a 409
   fingerprint-mismatch from `/ingest` *fetches the new bundle*; it
   does not silently retry against the old fingerprint.
4. **Local-first telemetry.** Network outages are the rule, not the
   exception. Numeric data is stored on the device in Mobius and
   uploaded in batches when a path is available; what survives a long
   outage is what the Mobius history still holds (§5.4), a documented
   property rather than a surprise.
5. **No backend RPC for runtime decisions.** The device decides what
   to publish, when to reconnect, what to retain locally, and which
   streams are reported immediately and which are batched (that
   choice belongs to the application layer, `soot_device`). The
   backend provides the contract; the device runs against it.
6. **Declarative is sugar.** Anything the DSL does, the operator can
   do by hand against the imperative API and get the same behavior.

## 3. The protocol contract — five behaviors

Repeated from `SPEC.md` §6 for the device-side audience:

1. **Identity.** Operate with an mTLS cert from the framework's PKI.
   Honor enrollment flow on first boot.
2. **Shadow.** Subscribe to desired topic, publish to reported topic,
   reconcile on delta. Persistence of last-known shadow recommended
   but not required.
3. **Commands.** Subscribe to command topics, dispatch to handlers,
   publish responses with correlation IDs and content type.
4. **Telemetry.** Produce Arrow IPC stream batches conforming to the
   active schema, include monotonic sequence numbers per stream, and
   deliver them to the ingest endpoint. Keep data on the device during
   connectivity loss.
5. **Contract refresh.** Poll or subscribe for contract bundle
   changes, reconfigure on bundle version change. Handle
   schema-mismatch rejections from the ingest endpoint by fetching
   the new bundle.

A non-Elixir device implementation that honors these five behaviors
at the wire level is a first-class participant. The libraries below
implement them in Elixir / Nerves; replication in another language is
expected and supported.

## 4. Library map

| Library                       | Role                                                                   |
|-------------------------------|------------------------------------------------------------------------|
| `soot_device_protocol`        | Imperative implementation of the five behaviors. Ships as a set of supervised GenServers with documented APIs and replaceable behaviors. |
| `soot_device`                 | Declarative DSL on top of `soot_device_protocol`. Compile-time generation that wires the imperative components from a `device do …` block. |
| `soot_device_test`            | Not a package. The fixtures it was meant to hold (in-memory MQTT transport, ingest plug, signed test bundles) ship in `soot_device_protocol` (§7). |

Boundary rules (mirroring `SPEC.md` §4):

* `soot_device_protocol` and `soot_device` are separate packages so
  the imperative layer is usable without pulling in the DSL framework.
  Neither is on Hex yet; both are consumed as GitHub dependencies.
* No device library depends on a backend library at runtime. The
  device fetches the contract bundle over HTTPS; it does not import
  `soot_core` / `soot_telemetry` / etc.
* Cert / topic / schema knowledge flows entirely through the contract
  bundle — never through hardcoded constants.

## 5. `soot_device_protocol` — imperative layer

This is the substantive engineering effort. The DSL is sugar; this is
the code.

### 5.1 Components

Each component is a GenServer (or supervisor of GenServers). All are
replaceable through behaviors so an operator can swap a default
implementation for one that fits a constrained target (e.g. a static
shadow for a sensor that has no settable state).

#### `SootDeviceProtocol.MQTT.Client`

Wrapper around an MQTT 5 client behind a transport behaviour. The
real transport is `:emqtt` (the same client `ash_mqtt`'s runtime uses
on the backend), an *optional* dependency because it builds the
`quicer` NIF; `MQTT.Transport.Test` is an in-memory transport for
host tests. Connects with mTLS using the operational cert + key from
the device's identity store.

API:

* `connect/2`, `disconnect/1`
* `publish/4` — topic, payload, qos, properties
* `subscribe/3` — filter, qos, handler MFA / function

Handles MQTT 5 properties on inbound messages (response_topic,
correlation_data, content_type) and surfaces them to the caller.

#### `SootDeviceProtocol.Shadow.Sync`

Reconciles desired and reported state for the device's shadow. On
boot:

1. Subscribes to `<base>/desired` and `<base>/delta`.
2. Reads persisted shadow from local storage (a file under
   `:persistence_dir`).
3. Publishes `<base>/reported` with the persisted state.

On `<base>/desired` updates:

* Diffs against current reported state.
* Calls each registered handler for changed top-level keys.
* On handler success, updates persisted state and publishes
  `<base>/reported`.
* On handler error, leaves reported as-is and logs.

On `<base>/delta` (server's view of difference):

* Same as `<base>/desired` but for keys the server explicitly flagged.

API:

* `start_link/1` with `:base_topic`, `:storage`, `:handlers` (a
  `%{key => handler_fun}` map).
* `report/2` — push a reported-state update for `key`. Used by code
  outside the desired-state flow (e.g. uptime counter).
* `current/1` — read the device's current view of reported state.

#### `SootDeviceProtocol.Commands.Dispatcher`

Subscribes to `<command_topic>` patterns from the contract's
`commands.json`. On inbound:

* Validates payload against `payload_format` declared in the bundle.
* Calls the registered handler for that command.
* Publishes a reply if the request had `response_topic` and
  `correlation_data`.

API:

* `start_link/1` with `:commands` (a `%{name => handler_fun}` map).
* `register/3` — add a command at runtime.

Operator-supplied handlers are pure functions of `(payload, meta) ->
{:reply, body} | :ok | {:error, reason}`. The dispatcher takes care
of correlation and reply-topic publication.

#### `SootDeviceProtocol.Telemetry.Pipeline`

Uploads telemetry to `POST /ingest/<stream>` on the backend,
mTLS-authenticated with the operational identity, with the headers
`SootTelemetry.Plug.Ingest` requires (`x-stream`,
`x-schema-fingerprint`, `x-sequence-start`, `x-sequence-end`). The
body is an Arrow IPC *stream* (content type
`application/vnd.apache.arrow.stream`) produced by
`Telemetry.Encoder.Arrow` from the stream's schema descriptor in the
contract bundle. The backend hands the body to ClickHouse unchanged
as `FORMAT ArrowStream`, so the columns must match the declared
fields exactly: `server_set` fields are not sent, the `monotonic`
field carries the row's sequence number, and required fields are
validated before encoding.

The pipeline does not own a telemetry buffer. Mobius (§5.4) is the
on-device store for numeric data; the pipeline is given the name of a
Mobius instance that the host application (or `soot_device`) starts.
Each stream runs in one of two modes:

* **batch.** The stream's numeric fields are bound to Mobius metrics
  (metric name, metric type, tags). On each upload interval the
  pipeline reads Mobius history from a persisted per-stream cursor up
  to now at the stream's resolution, joins the metrics by timestamp
  into one row per window (`Telemetry.Windows`), encodes and posts.
  The cursor and the sequence high-water mark are persisted through
  `SootDeviceProtocol.Storage` and advance only when the backend
  accepts the batch, so a restart neither repeats nor skips windows.
* **immediate.** A row is encoded and posted as soon as it is
  reported. A small bounded in-memory outbox (`Telemetry.Outbox`)
  with capped exponential backoff covers transient failures; it does
  not survive a restart. The same measurement still lands in Mobius
  when a metric is defined for it.

A stream uploads nothing until the contract bundle has supplied its
fingerprint and descriptor. Response handling: transient HTTP errors
keep the data and back off; `409` (fingerprint mismatch or sequence
regression) triggers a contract refresh; `410` / `423` (stream
retired / paused) stop uploads for that stream until the contract
says otherwise.

API:

* `report/3` — stream name and row, for immediate streams.
* `configure_stream/3`, `apply_contract/2` — stream configuration
  and the fingerprints/descriptors from a new bundle.
* `flush/1` — force an upload attempt.
* `stats/1` — per-stream cursor, sequence and outbox state.

#### `SootDeviceProtocol.Contract.Refresh`

Periodically (default every 5 min, configurable) GETs
`/.well-known/soot/contract`; if the manifest's fingerprint differs
from the locally-cached one, fetches the asset paths it cares about
and verifies the manifest signature against the trust chain it
already has. On success:

* Reconfigures the MQTT client's subscriptions per the new
  `topics.json`.
* Hands the bundle to the telemetry pipeline
  (`Telemetry.Pipeline.apply_contract/2`), which takes each stream's
  fingerprint and schema descriptor from it.
* Persists the new bundle locally.

On failure (network, signature mismatch): retries with backoff;
keeps using the previous bundle until refresh succeeds.

API:

* `start_link/1` with `:url`, `:trust_pems`, `:storage`,
  `:on_change` callback.
* `force_refresh/0` — used by the telemetry pipeline when it gets a
  fingerprint-mismatch rejection.

#### `SootDeviceProtocol.Enrollment`

Bootstrap: on first boot, the device has a bootstrap cert (burned
in at manufacturing time, or shipped via the operator's
provisioning channel). It generates a fresh keypair and submits a
CSR to `POST /enroll` along with the bootstrap-cert-authenticated
mTLS connection. Receives the operational cert chain, persists it,
and switches subsequent connections to the new identity.

API:

* `start_link/1` with `:bootstrap_cert`, `:bootstrap_key`,
  `:enroll_url`, `:storage`.
* `enrolled?/0` — boolean; used by the supervisor to decide whether
  to start the operational stack.

### 5.2 Storage abstraction

A small `SootDeviceProtocol.Storage` behavior with a
`Local` (file-system, default for Nerves) and a `Memory` (ETS,
for the host VM and tests) implementation. This is a key/value store
for identity, the cached bundle, shadow state, upload cursors and
sequence numbers; telemetry data itself lives in Mobius. Components that persist
across reboots take a storage handle in their start_link opts.

### 5.3 Supervision tree

```
SootDeviceProtocol.Supervisor (:rest_for_one)
├─ Enrollment   (if not enrolled, blocks the rest)
├─ MQTT.Client
├─ Contract.Refresh
├─ Shadow.Sync
├─ Commands.Dispatcher
└─ Telemetry.Pipeline
```

`:rest_for_one` so a transport layer crash takes the dependent
processes down with it. Storage is opened by the caller and passed
in. Mobius is started by the caller before this supervisor and named
through the pipeline's `:mobius` option; the protocol layer never
starts it.

### 5.4 On-device data — Mobius and Arrow

Devices need a place to hold numeric data: sensor readings being
aggregated locally, BEAM and application metrics, and whatever is
waiting for the next upload. [Mobius](https://github.com/mobius-home/mobius)
is that place, for sensor data and device metrics alike. It is a
small pure-Elixir round-robin store fed by ordinary `:telemetry`
events through `Telemetry.Metrics` definitions, which is how Nerves
devices already measure themselves.

How values move:

* **In.** Application code (or a `soot_device` sampler) calls
  `:telemetry.execute/3`. Mobius records each metric the host
  registered: `last_value`, `counter`, `sum` or `summary`.
* **Aggregation.** Mobius keeps tiered history. With its default
  tiers that is per-second snapshots for 2 minutes, per-minute for
  2 hours, hourly for 2 days and daily for 60 days.
* **Out.** For a batch stream the pipeline reads the history since
  its cursor and builds one row per resolution window: the value at
  the end of the window for `last_value`, the increase over the
  window for `counter` / `sum`, and the average (or another
  statistic) for `summary`. Rows are encoded as an Arrow IPC stream
  with the pure-Elixir [`arrow`](https://github.com/lawik/arrow)
  library and posted to the ingest endpoint.

Outage semantics follow from the tiers and are stated to operators
as such. A stream with a one-minute resolution catches up with full
one-minute rows after an outage of up to 2 hours; a longer outage is
filled in with one row per hour, then one per day, and nothing older
than 60 days. In the coarser rows counter/sum increases and summary
statistics remain exact for the stretch each row covers, while
last-value columns hold only the value at each retained snapshot. A
sub-minute resolution only holds over the per-second tier. Mobius
history survives a reboot as far as it was saved: on clean shutdown
and every `autosave_interval` seconds when set.

Non-numeric or event-shaped data (a door opening, a fault code) does
not fit a metrics store; it goes through an immediate stream and is
posted row by row.

Boundary rule: Mobius and `arrow` know nothing about soot. The
protocol layer reads Mobius through `Telemetry.MobiusReader` and takes
the instance name as an option.

### 5.5 Non-goals for v1

Carried over from `SPEC.md` §6:

* No shared resource code with the backend. The backend `Device` and
  the device's self-knowledge have different lifecycles, validation
  rules, and access patterns.
* No higher-level "fleet behaviors" library on the device side. Each
  device knows itself; cross-device coordination is the backend's
  job.
* No device-side admin / debugging UI. Devices don't ship a
  webserver; they emit logs and shadow updates.

## 6. `soot_device` — declarative layer

A Spark DSL on top of `soot_device_protocol`. The DSL contains very
little runtime code of its own — mostly compile-time generation that
produces the same configuration and callback wiring an imperative user
would have written by hand.

### 6.1 DSL surface

```elixir
defmodule MyDevice do
  use SootDevice,
    contract_url: "https://soot.example.com/.well-known/soot/contract",
    enroll_url: "https://soot.example.com/enroll",
    serial: "ACME-EU-WIDGET-0001-000001"

  identity do
    bootstrap_cert_path "/etc/soot/bootstrap.pem"
    bootstrap_key_path "/etc/soot/bootstrap.key"
    trust_pem_path "/etc/soot/trust.pem"
    storage_dir "/data/soot"
  end

  shadow do
    on_change :led, &MyDevice.handle_led/2
    report :firmware_version, value: "1.4.0"
    report :uptime_s, value: &MyDevice.uptime/0, every: {1, :minute}
  end

  commands do
    handle :reboot, &MyDevice.handle_reboot/2, payload_format: :empty
  end

  telemetry do
    # Batched: one row per minute, uploaded every five.
    stream :environment do
      report :batch, every: {5, :minute}, resolution: {1, :minute}
      metric :temperature_c, :last_value
      metric :humidity, :summary
      metric :door_opens, :counter, "door.opened.count"
      sample interval: {1, :second}, source: &MyDevice.read_environment/0
    end

    # Immediate: each row goes out when it is reported.
    stream :door do
      report :immediate
    end
  end
end
```

The `telemetry` section is where the application-layer decision
lives: each stream is either `report :batch` (rows derived from
Mobius history on an interval) or `report :immediate` (each row
posted when `MyDevice.report/2` is called or the stream's sampler
returns one). `metric field, type` registers a Mobius metric and
binds it to a field of the stream's schema; `sample` starts a
sampler process that calls `source` and emits the `:telemetry`
events that feed Mobius. Verifiers reject nonsense such as a batch
stream without metrics.

Two further sections configure what runs next to the protocol
components:

* `mobius do … end` — the Mobius instance the device starts
  (persistence directory, default `/data`; autosave interval, default
  300 s; an optional clock gate for devices that boot without the
  time; extra metrics), or `start? false` when the host runs its own.
  A small set of BEAM self-metrics (`soot_device.vm.*`: memory,
  process count, run queue, atom count, port count) is recorded into
  the same instance by default.
* `health do … end` — [MobiusSmarts](https://github.com/lawik/mobius_smarts)
  watches the Mobius history for anomalies. It starts with a tame
  default (memory, process count and run queue at one-minute
  resolution, a budget of one false alarm a week, no ceilings or
  trend projections unless declared) and can be adjusted or disabled.
  `MyDevice.health/0` returns its status; findings are also emitted
  as `:telemetry` events. Delivering alerts is the application's job.

MQTT connection options are not part of the DSL; they are passed
when the device is started (`{MyDevice, mqtt: [...]}`).

### 6.2 Compile-time generation

`use SootDevice` expands into a supervisor with the
`SootDeviceProtocol.*` components configured from the DSL. The
generated supervisor calls into the imperative layer; nothing magical
happens at runtime that an imperative user couldn't replicate by hand.

### 6.3 Mixing surfaces

A `soot_device`-using module can drop into raw imperative calls for a
component the DSL doesn't anticipate (e.g. a custom
`SootDeviceProtocol.Telemetry.Pipeline` that compresses payloads
before upload). Both surfaces operate on the same imperative
implementation; there is no "around" path.

## 7. Test fixtures and simulators

**Status:** implemented inside `soot_device_protocol` as
`SootDeviceProtocol.Test.*` and `MQTT.Transport.Test` (they ship in
`lib/` so downstream suites can use them); there is no separate
`soot_device_test` package.

Used by the device libraries' own test suites and by operators
testing their device firmware against a synthetic backend.

### 7.1 In-memory broker shim

`SootDeviceProtocol.MQTT.Transport.Test`: an in-memory transport that
records publishes, lets tests inject inbound messages, and supports
the property fields (`response_topic`, `correlation_data`,
`content_type`) the runtime relies on.

### 7.2 In-memory ingest endpoint

`SootDeviceProtocol.Test.Ingest`: a `Plug` that behaves like
`SootTelemetry.Plug.Ingest`. It validates headers, decodes the Arrow
body, and exposes what was uploaded to tests. `Test.PlugHTTP` is an
HTTP client that calls a plug in-process; `Test.FakeHTTP` returns
stubbed responses.

### 7.3 Fake contract bundle producer

`SootDeviceProtocol.Test.PKI`: an ephemeral CA plus signed contract
bundles structurally identical to what `soot_contracts` emits,
without needing a running backend.

## 8. Build phases

Each phase produces a working device library that an operator can
flash to a Nerves target and exercise against the backend stack
already running from `SPEC.md` v0.1.

**Status:** D1–D4 are implemented. D5 is partly done: the QEMU test
suite is generated by `mix soot_device.gen.tests` and the fixtures
exist (§7); the `soot_device_nerves` shim is planned.

### Phase D1 — `soot_device_protocol` skeleton + enrollment + contract refresh

* Storage abstraction.
* `Enrollment` against `/enroll`.
* `Contract.Refresh` against `/.well-known/soot/contract`.
* `MQTT.Client` connecting with the operational cert.
* Smoke test: a device boots, enrolls, fetches the bundle, and
  connects to the broker.

**Owner:** Single instance. No backend changes required.

### Phase D2 — Shadow sync + commands dispatcher

* `Shadow.Sync` with desired/reported reconciliation, persistent
  storage, handler dispatch.
* `Commands.Dispatcher` with payload validation against the
  bundle's `commands.json`, correlation handling, reply
  publication.
* Smoke test: backend pushes a desired-state update; device updates
  reported within a defined window.

**Owner:** Single instance. Depends on D1.

### Phase D3 — Telemetry pipeline

* Arrow IPC encoder driven by the contract's schema descriptor.
* Batch streams read from Mobius history with a persisted cursor;
  immediate streams with a bounded in-memory outbox.
* HTTPS uploader against `/ingest/<stream>`.
* Schema-fingerprint mismatch handling: trigger
  `Contract.Refresh.force_refresh/0` on 409.
* Cursor and sequence-number persistence across reboots.
* Interoperability check: an encoded batch inserted into a real
  ClickHouse as `FORMAT ArrowStream` and read back.

**Owner:** Single instance. Depends on D1; can run in parallel with
D2.

### Phase D4 — `soot_device` declarative layer

* Spark DSL, including the batch/immediate decision per stream,
  samplers, the Mobius instance, self-metrics and health.
* Compile-time generation into a supervisor + configured imperative
  components.
* Documentation: how to mix DSL and imperative for a single device.

**Owner:** Single instance. Depends on D1 + D2 + D3.

### Phase D5 — Nerves integration + simulators + e2e tests

* `:soot_device_nerves` shim with sensible Nerves defaults
  (storage, time sync, system clock fallback). Planned.
* Simulators (§7).
* End-to-end test rig: Nerves QEMU + backend stack, exercises every
  protocol behavior.
* Documentation: device firmware quickstart from "I have a Nerves
  project" to "my device shows up in the admin UI".

**Owner:** Single instance. Depends on D1–D4.

## 9. Dependencies

The dependencies the two libraries actually carry:

| dep                     | purpose                                            | notes |
|-------------------------|----------------------------------------------------|-------|
| `:mobius`               | on-device store for sensor data and metrics         | pure Elixir; GitHub `main` |
| `:arrow`                | Arrow IPC stream encoding for ingest batches        | pure Elixir; GitHub `main` (0.2 line) |
| `:mobius_smarts`        | health detection over Mobius history (`soot_device` only) | brings `nx` on its pure-Elixir binary backend |
| `:emqtt`                | MQTT 5 client                                       | optional; builds the `quicer` NIF |
| `:httpc` (OTP `inets`)  | HTTPS client for enroll, bundle fetch and ingest    | default `HTTPClient` implementation; the behaviour is swappable |
| `:x509`                 | cert + CSR ops                                      | already used backend-side |
| `:telemetry`, `:telemetry_metrics` | event emission and metric definitions    | per §10.1 |
| `:spark`                | DSL (`soot_device` only)                            | |

Nerves-target portability dictates avoiding C NIFs: nothing in the
default dependency set has one. The only NIF is behind the optional
`:emqtt` transport.

## 10. Cross-cutting

### 10.1 Observability

The same `:telemetry` events backend-side: each component emits
events for connect/disconnect/publish/subscribe. Operators wire to
their preferred handler.

### 10.2 Audit

Devices don't ship audit logs to the backend on every action; they
emit shadow `reported` updates for state-changing events. The audit
trail lives in `ash_paper_trail` on the backend, populated from
shadow updates.

### 10.3 Testing strategy

* `soot_device_protocol` and `soot_device` unit tests run on the
  host VM with no Nerves target needed; the storage and broker
  layers swap to in-memory fixtures.
* The QEMU suite generated into a device project by
  `mix soot_device.gen.tests` runs against a Nerves QEMU target.
* The end-to-end run lives in the `soot` repository
  (`scripts/integration_e2e.sh`, see `INTEGRATION-SPEC.md`): it boots
  the backend stack and exercises the protocol against it.

## 11. Open questions (defer)

Not decided.

* **Shadow conflict resolution.** v0.1 of the device side does the
  same last-write-wins as the backend's `SootCore.DeviceShadow`. If
  backend `SPEC-2.md` §5.5 lands first, the device side picks up the
  per-attribute strategy passively.
* **OTA on the device.** `SPEC-2.md` §5.3 covers backend OTA via
  NervesHub; the device side's NervesHub integration is well-trodden
  and stays out of this spec.
* **Edge gateway internals.** A gateway is a special-case
  `soot_device` deployment that forwards on behalf of inner devices.
  Details once the backend's edge-gateway pattern (`SPEC-2.md` §5.4)
  has shape.
* **Power-constrained scheduling.** Devices that wake briefly,
  upload, sleep. The protocol supports it (batch uploads are single
  requests; MQTT 5 sticky sessions); a Nerves helper for this pattern
  is a follow-up.

## 12. Handoff notes

* **Read this entire document plus `SPEC.md` §6 before starting your
  phase.** The architecture is in §6 of the original spec; this doc
  fleshes out the libraries, not the architecture.
* **Each phase has a one-page scope/non-goals derived from the
  matching section here.** Stick to it.
* **The protocol contract is the wire format of the bundle, not this
  spec.** When in doubt about what a behavior should do, refer to
  `soot_contracts`'s emitted bundle for the active backend.
* **Tests ship with features.** Same rule as backend.
* **No backend-resource imports on the device side, ever.** The
  bundle is the interface.
