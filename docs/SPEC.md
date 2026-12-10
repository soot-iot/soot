# Soot — IoT Framework on Ash — Specification

**Status:** Backend v0.1. §5.1–§5.8 are implemented in the repositories named in §4 (each library's README is authoritative for exact module, option and task names; this document is the design they were built from). §3 "Scaling exit" is documented, not built. §6 (device side) is implemented in `soot_device_protocol` and `soot_device` and specified in `DEVICE-SPEC.md`. Individual items that were specified here but not built are marked *(planned)* or *(not built)* inline.
**Audience:** Library implementers (including Claude Code instances picking up phase work)

## 1. Purpose

A framework and library set for building IoT systems on Elixir + Ash that enshrines best practices as defaults: MQTT with mTLS, a clean OLTP/OLAP split, factory provisioning with proper PKI, and analytical rollups over fleet segments.

The system developer using this framework builds a normal Ash application. They get device, tenant, certificate, telemetry stream, and segment resources out of the box, plus a Cinder-based admin UI to drop into their own Phoenix LiveView app, plus generated broker config and ClickHouse migrations. They keep all of Ash's flexibility for their domain-specific resources.

This spec covers the **backend** in detail. Device-side libraries are sketched at the architecture level only (§6); `DEVICE-SPEC.md` specifies them.

## 2. Principles

1. **Lean by default, scalable by design.** A small operator should be able to stand the system up with one Elixir app, one broker (EMQX or Mosquitto), and ClickHouse — nothing else mandatory. The architecture must not foreclose scaling out (separate ingest service, sharded broker, etc.) but must not require it.
2. **OLTP and OLAP are separate concerns.** Transactional/shadow/configuration state lives in Ash resources backed by Postgres (or SQLite for small deployments). Telemetry lives in ClickHouse. They are bridged by explicit contracts, not by trying to make one tool do both jobs.
3. **mTLS is the identity foundation.** Same CA, same certs, same revocation story for MQTT and for the Arrow ingest endpoint. No cloud-vendor-specific plumbing in the default path.
4. **The BEAM is not on the telemetry hot path** *as a default*, but the lean topology lets the Elixir app handle ingest directly until volume justifies a separate service. The framework supports both without rewrites.
5. **Backend declares contracts; devices and infrastructure consume them.** Topic patterns, payload schemas, command envelopes, shadow shapes, and ClickHouse DDL are all derived from Ash resource definitions. One source of truth, multiple generated artifacts. On the device side, the declarative layer (Ash DSLs) configures and orchestrates the imperative layer (working MQTT/shadow/command/telemetry/contract-refresh implementations) — they are not parallel paths but the same machine accessed through different interfaces.
6. **Ash extensions, not bespoke runtime.** Each library is an Ash extension or generates Ash resources, in the spirit of `ash_authentication`. Users can override, customize, and ignore pieces.
7. **Escape hatches are first-class.** High-level Ash DSLs are the golden path; underlying imperative primitives are not "lower-level alternatives" but the actual implementation, documented and usable directly for users who need them.

## 3. Default Topology

```
                        ┌──────────────────────────┐
                        │    Operator's Phoenix    │
                        │     LiveView app         │
                        │  (Cinder admin views)    │
                        └────────────┬─────────────┘
                                     │
   ┌─────────┐  mTLS MQTT   ┌────────▼─────────┐    TLS    ┌────────────┐
   │ Devices │◀────────────▶│ EMQX / Mosquitto │           │ ClickHouse │
   └────┬────┘              └────────┬─────────┘◀────┬─────└────────────┘
        │                            │ backend's MQTT  │
        │ mTLS HTTPS (Arrow)         │ user; EMQX asks │ TLS, service user,
        │                            │ /broker/auth    │ generated DDL
        │                            │                 │
        ▼                            ▼                 │
   ┌────────────────────────────────────────────────┐  │
   │           Operator's Ash Application           ├──┘
   │  (ash_pki, soot_core, ash_mqtt,             │
   │   soot_telemetry, soot_segments)         │
   └────────────────────────────────────────────────┘
```

- **Devices** authenticate to broker and ingest endpoint with the same mTLS identity: the operational certificate issued at enrollment. On MQTT a device is client id = device id, username = tenant id, and the broker ties both to the certificate (§5.2 "MQTT identity").
- **MQTT** carries commands, shadow updates, alerts, and low-volume events. JSON or CBOR payloads where rule-engine introspection helps; opaque payloads where it doesn't.
- **Arrow ingest endpoint** is hosted by the Ash app itself in the lean topology. Devices POST Arrow IPC stream batches over mTLS; the app decodes and validates each body against the stream's schema and sequence range, then sends it to ClickHouse as one `INSERT ... FORMAT ArrowStream` over ClickHouse's HTTP interface.
- **The backend is an MQTT client too.** It connects as a broker user with access to every topic, serves declared actions, stores what devices report on their shadow topics and sends commands (`ash_mqtt`'s runtime, wired to `soot_core` by `Soot.MQTT`, §5.8). EMQX calls back into the app over HTTP for one thing: `POST /broker/auth`, to ask whether a client certificate belongs to the client id and username it claims. Broker rule-engine webhooks are not used.
- **ClickHouse** is reached via TLS with a single service user from the Ash app. Per-device authorization happens in the app before insert; ClickHouse does not need per-device identity.
- **Admin UI** is composed by the operator using Cinder components shipped by `soot_admin`, hosted in their own Phoenix LiveView app.

### Scaling exit (documented, not built)

- Separate Rust/Go ingest service consumes the same `soot_telemetry` policy projection and writes to ClickHouse directly.
- Broker scaled horizontally (EMQX cluster) with rule definitions pushed via admin API.
- Optional Kafka/Redpanda layer for replay and stream processing.

The framework does not ship these. It ships the contracts that make them swappable.

## 4. Library Map

The `ash_*` prefix is reserved for genuinely independent Ash extensions — packages that make sense outside this framework and could be picked up standalone. The `soot_*` prefix marks packages that are part of the integrated Soot solution and presume the rest of the stack. Two packages cross that line as standalone Ash extensions; everything else is Soot.

| Library | Role | Depends on |
|---|---|---|
| `ash_pki` | CA hierarchy, cert issuance, revocation, HSM/import strategies | Ash |
| `soot_core` | Device, Tenant, SerialScheme, ProductionBatch, Enrollment; state machine; multi-tenancy primitives | `ash_pki` |
| `ash_mqtt` | MQTT as Ash transport; resource extension; broker config generation | Ash |
| `soot_telemetry` | Telemetry.Stream, Telemetry.Schema, Arrow ingest endpoint, ClickHouse DDL generator | `soot_core` |
| `soot_segments` | Segment resource; rollup compilation to ClickHouse materialized views | `soot_telemetry` |
| `soot_contracts` | Contract bundle generator (descriptors consumed by device libraries) | `soot_core`, `ash_mqtt`, `soot_telemetry` |
| `soot_admin` | Cinder table configs and LiveView components for IoT resources | `soot_core`, `soot_telemetry`, `soot_segments` |
| `soot` | Umbrella/meta-package: defaults, mix tasks, broker templates, demo | all of the above |

### Boundary notes

- **`ash_pki` is independent of IoT.** It deals in CAs, certs, keys, revocation. Reusable outside this framework.
- **`ash_mqtt` is independent of IoT.** It is "MQTT as Ash transport," analogous to `ash_graphql`. Topic conventions for IoT live in `soot_core`.
- **`soot_telemetry` and `soot_segments` are split** because telemetry ingest and analytical rollups have different lifecycles. Some users want telemetry without rollups.
- **`soot_contracts` is the single source of "what does the device need to know"** — it consumes the resource definitions from the other packages and emits language-agnostic descriptor bundles. This is where the device-side and backend-side meet. No shared runtime code.
- **`soot_admin` provides building blocks, not a finished app.** The operator drops Cinder tables and LiveView components into their own Phoenix application. Hard-coding the admin UI route structure or auth into the framework is out of scope.

## 5. Backend Libraries — Detailed

### 5.1 `ash_pki`

**Resources (generated, customizable like `ash_authentication` user resource):**

- `CertificateAuthority` — root or intermediate CA. Attributes: name, role (root/intermediate), parent, key strategy, validity, status.
- `Certificate` — issued certificate. Attributes: subject, SAN, serial, issued_by, valid_from/to, status, revocation_reason, revoked_at, fingerprint, key_strategy.
- `RevocationList` — generated CRLs with publication metadata.
- `EnrollmentToken` — short-lived bootstrap credential (covered jointly with `soot_core`).

**Key strategies (extension point, mirroring `ash_authentication` strategy pattern), a per-CA attribute:**

- `:software` — keys generated by the application and stored as PEM in the CA row (default; for development and small fleets). Not encrypted at rest; a field policy shows the key descriptor only to the system actors that sign.
- `:pkcs11` — signing with a key held in an HSM via PKCS#11. Generating keys inside the token is not built.
- `:imported` — keys never leave the device (pre-provisioned silicon: ATECC, OPTIGA, EdgeLock). Backend stores the public cert chain and trusts the chain of custody from the silicon vendor.
- A cloud KMS strategy was specified here and is *(not built)*.

**Actions** (see the `ash_pki` README for arguments):

- `Certificate.issue` — sign a CSR with a given CA from a template (`:client`, `:server`); `:subject` replaces the CSR's subject, which is how `soot_core` names operational certificates.
- `Certificate.revoke` — mark revoked; the mTLS plug honours it at once. Publishing a CRL is a separate step.
- `Certificate.import` / `mix ash_pki.import_certs` — for pre-provisioned devices.
- `CertificateAuthority.create_root`, `create_intermediate`, `register`, `rotate` (retire), `revoke`. Cross-signing on rotation is *(not built)*.
- `RevocationList.publish` — sign and store the CA's CRL. Not triggered by revoking and not scheduled: the application publishes after a revocation and before `next_update`.

**Mix tasks:**

- `mix ash_pki.init` — generate root CA, intermediate and a server certificate, write the trust material to `priv/pki`.
- `mix ash_pki.gen.cert` — issue a cert for a named subject (the broker's server certificate, for one).

**Plugs:**

- `AshPki.Plug.MTLS` — reads the client certificate from the TLS connection (Bandit), validates the chain against the active root CAs, checks revocation and CA status in the database, and exposes the verified cert to the rest of the pipeline. A verified-header mode exists for deployments behind a TLS-terminating proxy and requires naming the trusted proxies.
- `AshPki.Plug.CRL` — serves each CA's current CRL. With `config :ash_pki, crl_base_url:` set, issued certificates carry `<base>/<ca id>.crl` as their CRL distribution point.

**Non-goals for v1:** cross-CA federation, certificate transparency log integration, automated ACME issuance.

### 5.2 `soot_core`

**Resources:**

- `Tenant` — top-level isolation boundary. Used for SAN/CN conventions, topic prefixes, ClickHouse row policies. Required from the start; multi-tenancy retrofitted is painful.
- `SerialScheme` — describes serial number format. Configurable: prefix (tenant/region/SKU), batch component, sequence, optional check digit (Luhn or custom). Validates serials on creation.
- `ProductionBatch` — manufacturing batch. Bulk-creates Devices in `:unprovisioned` state. CSV import action for the manufacturing line.
- `Device` — the unit. Attributes: serial, tenant, model, batch, state, bootstrap_certificate_id, operational_certificate_id, last_seen_at, metadata.
- `DeviceShadow` — one row per device: `desired` and `reported` documents and a version. `SootCore.Shadows` (`fetch/2`, `put_reported/3`, `put_desired/3`) is the interface a broker bridge uses; a change of `desired` is announced to `config :soot_core, :shadow_desired_subscribers`.
- `EnrollmentToken` (generated as `<App>.DeviceEnrollmentToken`) — single-use bootstrap credential. Attributes: token (hashed), device_id, valid_until, used_at.

**Device state machine** (using `AshStateMachine`):

```
unprovisioned → bootstrapped → operational
                     ⇅              ⇅
                     └─ quarantined ─┘
```

`bootstrapped`, `operational` and `quarantined` devices can be retired.

- `unprovisioned`: in DB, no cert.
- `bootstrapped`: has a bootstrap cert valid only for `/enroll` endpoint.
- `operational`: has an operational cert; full telemetry and command rights per policy.
- `quarantined`: connection rejected at policy layer; cert not yet revoked. Fast kill switch. `unquarantine` returns the device to where it was: `operational` if it has enrolled (it has an `operational_certificate_id`), `bootstrapped` if it has not, so that it can still enroll.
- `retired`: end-of-life; cert revoked, retained for audit.

**Enrollment endpoint:**

- `POST /enroll` — accepts CSR + enrollment token over a connection authenticated with the bootstrap cert. Validates, issues the operational cert via `ash_pki`, transitions the device to `operational`, and answers with the certificate, its chain, `device_id`, `tenant_id`, `serial` and `identity_uri`.
- Only the CSR's public key is used. The backend writes the names: subject `/O=<tenant_id>/CN=<device_id>` and the URI SAN `urn:soot:tenant:<tenant_id>:device:<device_id>`.
- The token is consumed atomically and works once: a replay is `403 invalid_token`, a device that is not `bootstrapped` `409 transition_failed`, a bad CSR `400 invalid_csr`.

**MQTT identity:**

- A device connects with username = its tenant id and client id = its device id (both UUIDs, from the enroll response), presenting the operational certificate. The generated ACLs are written in those terms, so they isolate devices only if the broker refuses a client whose certificate does not belong to the ids it claims.
- **EMQX:** its HTTP authenticator asks `POST /broker/auth` (`SootCore.Plug.BrokerAuth`, shared secret) for every connection with a certificate. The answer is `allow` only when the certificate's subject is `O=<username>`, `CN=<clientid>`, the device is `operational` in an active tenant and that is its current operational certificate; `ignore` when there is no certificate, which sends backend users on to the built-in database.
- **Mosquitto** has no step that sees certificate, client id and username together. With `use_identity_as_username` the certificate's common name (the device id) becomes the username and the ACL is rendered against that (`--identity certificate`): devices are confined to topics carrying their own device id, the client id is free and the tenant segment of a topic is not bound.

**Multi-tenancy:**

- Tenant is threaded through every resource as a relationship and a policy filter (default policies ship as fragments, `SootCore.DefaultPolicies.*`; see `POLICY-SPEC.md`).
- The devices of a tenant that is not `active` do not resolve: suspending a tenant cuts its devices off from the HTTP endpoints at once and from the broker at their next connection.
- `SootCore.Plug.MTLS.Resolver` turns the verified certificate into the `Device` actor.

**Non-goals for v1:** device groups beyond tenant (covered by Segments), device-to-device relationships, fleet-wide actions (these belong in Segments + per-device commands).

### 5.3 `ash_mqtt`

Two distinct layers. Build them in this order; second depends on first.

#### Layer A: Resource extension and broker config generation

The `mqtt` DSL extension on a resource declares topic patterns, QoS, retain, payload format, and ACL policy.

```elixir
defmodule MyApp.Device.Events do
  use Ash.Resource, extensions: [AshMqtt.Resource]

  mqtt do
    qos 1
    payload_format :json  # or :cbor, :arrow_ipc, :opaque, :empty
    acl :device_owned

    topic "tenants/:tenant_id/devices/:device_id/events", as: :events, direction: :outbound
    topic "tenants/:tenant_id/notices", as: :notices, direction: :inbound, acl: :tenant_isolated
  end
end
```

`direction` is from the device's side. `:tenant_id` is filled with the client's username and `:device_id` with its client id.

**Compile target:** EMQX authorization rules (an `acl.conf`, loaded into a running broker's `file` authorization source with `mix soot.broker.push_emqx`) and Mosquitto ACL files (rendered to disk). `ash_mqtt`'s README describes the exact output.

**ACL generation:** each declaration's `acl` (`:device_owned`, `:tenant_isolated`, the public variants) and direction become allow rules for the client whose username and client id match the topic's placeholders, plus a deny-all. `--backend-user` names a user that may use every topic. Whether a client can claim another's ids is the broker's authentication (§5.2 "MQTT identity"): `mix ash_mqtt.gen.emqx_auth` / `push.emqx_auth` set up EMQX's certificate check, and `identity: :certificate` renders the rules against the certificate's common name.

**Schema validation** *(planned; no schema-registry integration is built)*: payloads are decoded in the declared format by whoever consumes the topic.

#### Layer B: Actions, commands and the runtime

Request/response over MQTT 5 (response topic, correlation data, content type), in both directions, as two different declarations:

```elixir
mqtt do
  # Served by the backend; a device calls it. Must be an Ash action of the resource.
  action :claim_config, topic: "tenants/:tenant_id/devices/:device_id/actions/claim_config", reply: true

  # Handled by the device; the backend sends it.
  command :reboot, topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot", payload_format: :empty
  command :read_config, topic: "tenants/:tenant_id/devices/:device_id/cmd/read_config", reply: true, timeout: 5_000
end
```

- `AshMqtt.Runtime.Listener` serves actions: a message on an action topic becomes a call of the Ash action, authorized, with the topic's placeholders overriding payload keys of the same name.
- `AshMqtt.Runtime.send_command/6` sends a command and, for `reply: true`, waits for the device's answer on `<topic>/reply/<id>`.
- Timeouts are explicit per action and command. Nothing is retried by the library.

**Device shadow as first-class:**

- `mqtt_shadow` DSL extension on a resource declares the base topic and the desired/reported attribute split.
- Generates the four standard topics (desired, reported, delta, get) with conventional shapes.
- `AshMqtt.Runtime.ShadowListener` is the backend side: it stores what a device reports through a pluggable `AshMqtt.Shadow.Store`, publishes the delta to the desired state, and answers `get`. `ash_mqtt` owns no table; in a Soot backend the store is `Soot.ShadowStore` over `SootCore.DeviceShadow` (§5.8).
- AWS IoT and Azure IoT both use this pattern; the topic layout follows the convention, the documents are plain maps without version metadata.

**Non-goals for v1:** sticky session management beyond MQTT 5 defaults, custom QoS upgrade/downgrade flows, topic aliases optimization.

### 5.4 `soot_telemetry`

**Resources** (generated into the host application on Postgres by the installer):

- `TelemetrySchema` — versioned schema descriptor. Attributes: stream name, version, fingerprint (computed), descriptor, status. Schemas are immutable once active; a changed declaration creates a new row.
- `TelemetryStream` — a registered stream. Attributes: name, module, tenant_scope, current_schema_id, clickhouse_table, retention, partitioning, status.
- `IngestSession` — per (device, stream): the sequence range of the last accepted batch, counters, and the claim that ties the accept decision to the write.

Streams are declared as modules, listed under `config :soot_telemetry, streams:` and registered into those tables at boot by `SootTelemetry.Registry`.

**Arrow schema declaration** (Ash attributes compile to Arrow schema):

```elixir
telemetry_stream do
  name :vibration
  fields do
    field :ts, :timestamp_us, required: true       # device-reported time
    field :ingest_ts, :timestamp_us, server_set: true  # server-ingest time
    field :device_id, :string, dictionary: true, server_set: true, required: true
    field :tenant_id, :string, dictionary: true, server_set: true, required: true
    field :axis_x, :float32
    field :axis_y, :float32
    field :axis_z, :float32
    field :sequence, :uint64, monotonic: true
  end
  retention months: 12
  clickhouse do
    engine "MergeTree"
    order_by [:tenant_id, :device_id, :ts]
    partition_by "toYYYYMM(ts)"
  end
end
```

Declarations are verified at compile time: `order_by` columns are declared and required; `device_id` and `tenant_id` are `server_set` (taken from the client certificate, never from the device); a per-tenant stream has `tenant_id` first in `order_by`.

**Ingest endpoint (`/ingest/:stream_name`):**

- A Plug (`SootTelemetry.Plug.Ingest`) mounted in the operator's endpoint behind `AshPki.Plug.MTLS` and `SootCore.Plug.MTLS.Resolver`.
- One `POST` per batch; the body is an Arrow IPC stream. It is decoded and checked against the schema (columns, types, required fields, row count = `end - start + 1`, the `monotonic` column carrying the row numbers); a body that fails is `400 invalid_body` and never reaches ClickHouse.
- Batch metadata in HTTP headers: `x-stream` (must equal the stream in the path), `x-schema-fingerprint`, `x-sequence-start`, `x-sequence-end`.
- The device is the one the client certificate resolves to; it must be `operational`.
- Schema fingerprint validated against the stream's current schema. Mismatch → `409 fingerprint_mismatch` with the expected fingerprint; the device fetches the new contract bundle.
- Sequence numbers per (device, stream), with no grace window. Against the last accepted batch: a start above the stored end is written; the same start and end is acknowledged (`204`) without writing (the device missed the response); the same start with a later end writes only the new rows; anything else at or below the stored end is `409 sequence_regression` with `seen_high_water`. The state is in Postgres, so it holds across restarts and nodes; two copies of a batch arriving at once cannot both be written (`503 upload_in_progress` for the loser).
- Server-set columns (`ingest_ts`, `device_id`, `tenant_id`) are added by the server in the `INSERT ... SELECT ... FROM input(...) FORMAT ArrowStream` statement.
- Insert over ClickHouse's HTTP interface, one per accepted batch, with an `insert_deduplication_token` so a retry after a crash between insert and bookkeeping is dropped by ClickHouse.

**Rate limits:**

- Token bucket per (device, stream) and per (tenant, stream).
- Reject with `429` + `Retry-After` and a structured body.

**Authorization (default policies, overridable):**

- Device's tenant must match stream tenant scope.
- Device must be in `operational` state.
- Device must not be quarantined.
- Stream must not be paused or retired.

**ClickHouse DDL:**

- `mix soot_telemetry.migrate` — creates the tables of the configured streams and applies additive changes (new columns, TTL, the deduplication window setting). A removed or retyped column is reported and left to the operator.
- `mix soot_telemetry.gen_migrations` — writes the `CREATE TABLE` statements to a file instead, for deployments that apply SQL with their own tooling.
- Breaking changes require a new schema version and a documented backfill path.

**Non-goals for v1:** automatic backfill on schema change, multi-region replication coordination, tiered storage / cold storage automation.

### 5.5 `soot_segments`

**Resources:**

- `Segment` — a named slice of the fleet × metrics × time. Attributes: name, filter (Ash filter expression over Devices, evaluated at compile time to a SQL predicate), source_stream, metrics (list of metric specs: column, aggregation, alias), granularity (1m/5m/1h/1d), retention, version, status, materialized_target.
- `SegmentVersion` — historical versions for reproducibility. New segment definition = new version row; old version's MV remains until explicitly retired.

**Compilation target:** ClickHouse materialized views (preferred) or projections. Choice depends on segment shape; framework picks reasonable default per granularity.

**Migration semantics:**

- Changing a segment definition does **not** silently invalidate historical data.
- New version creates a new MV with a date floor (no backfill by default).
- Old MV is marked deprecated; operator decides retention.
- Backfill is explicit: `mix soot_segments.gen_backfill --segment <module> --from <ts>` renders the `INSERT INTO ... SELECT` statement and the operator runs it. (Specified originally as a `Segment.backfill/2` action; the framework does not execute ClickHouse DDL/DML for segments itself.)

**Mix tasks:**

- `mix soot_segments.gen_migrations` — diff active segments vs. ClickHouse state, generate DDL.
- No `migrate` task for segments: the rendered DDL is applied by the operator.

**Query helpers:**

- `SootSegments.Query.sql(segment, from:, until:, dims:)` — composes SQL against the segment's current MV and returns the SQL string; running it is the caller's job. (Specified originally as a typed query returning Ash-style results; that is not built.)
- Cinder-friendly: `SootSegments.Query.cinder/2` returns `%{sql:, params:, columns:}` for the operator's Cinder helper.

**Non-goals for v1:** cross-segment joins, ad-hoc segment creation via UI, segment definitions over non-telemetry resources.

### 5.6 `soot_contracts`

The bridge between backend and device. **Read-only** from the device's perspective; the backend is the authority.

**Generates a contract bundle** (versioned, signed, served at a well-known endpoint). Keys are only ever added to these shapes; the `soot_contracts` README has each one in full.

- `manifest.json` — format version, generated_at, bundle fingerprint, `signed_by` (SHA-256 fingerprint of the signing CA certificate), signature, and the hash and size of every asset.
- `topics.json` — plain MQTT topics per resource: pattern, `as` name, direction (from the device's side), QoS, retain, payload format, ACL.
- `commands.json` — commands the backend sends and the device handles: name, topic, reply, reply_topic, timeout, payload and reply format, QoS.
- `actions.json` — requests the device sends and the backend serves, same shape.
- `shadow.json` — per shadow resource: base, the four topics, QoS, retain, payload format, desired and reported attributes.
- `broker.json` — host, port and TLS flag of the MQTT broker, and the fixed rules (MQTT 5, client certificate, client id = `device_id`, username = `tenant_id`). Present when `config :soot_contracts, broker:` is set.
- `streams/{name}.json` — stream metadata (schema fingerprint, ingest endpoint, sequence field).
- `streams/{name}.arrow_schema` — the stream's schema descriptor (a JSON document, despite the name).
- `pki/trust_chain.pem`, `pki/fingerprints.json` — the CA certificates devices should trust.
- `pki/crl_url.txt` — where the CRLs are, when `config :ash_pki, crl_base_url:` is set.

Topic patterns keep their `:tenant_id` / `:device_id` placeholders; the device fills in the ids enrollment gave it.

**Endpoints (served by the Ash app):**

- `GET /.well-known/soot/contract` — current bundle manifest.
- `GET /.well-known/soot/contract/:fingerprint/...` — bundle assets.
- mTLS-protected; devices fetch with their operational cert.

**Mix tasks:**

- `mix soot.contracts.build --signing-ca <name> --mqtt <resource> --stream <module>` — assemble the bundle from the named resource definitions, sign it with the CA's key and publish it as the current bundle.
- `mix soot.contracts.diff` — show diff between two bundle versions (for change review).

**Why this is the right shape:**

- Devices using `soot_device` (the declarative device package) take the broker address, every topic, QoS and payload format, and each telemetry stream's fingerprint and schema descriptor from the bundle; the descriptor drives the Arrow encoding of uploads. The device code only names handlers.
- Devices using lower-level Elixir/Nerves code (`soot_device_protocol`) consume the same bundle to configure their own MQTT subscriptions and upload schemas.
- Devices using non-Elixir runtimes (C, Rust, embedded) consume the JSON manifests directly.
- The backend never special-cases the device implementation. One contract, many runtimes.

**Non-goals for v1:** automatic device library code generation, schema migration negotiation (devices either match or fetch the new bundle).

### 5.7 `soot_admin`

Cinder-based building blocks for the operator's Phoenix LiveView admin app.

**Components:**

- `SootAdmin.DeviceTable` — Cinder table over Device, with status, last_seen_at, batch, certificate status. Filters and search out of the box.
- `SootAdmin.EnrollmentQueue` — devices in `unprovisioned`/`bootstrapped` states, with bulk actions.
- `SootAdmin.CertificateTable` — issued certs with status, expiry, revocation.
- `SootAdmin.TelemetryStreamPanel` — list streams, schema versions, ingest stats from `Telemetry.IngestSession`.
- `SootAdmin.SegmentTable` — segments with versions, status, last MV refresh.
- `SootAdmin.SegmentChart` — chart component over Segment data, suitable for dashboards.

**What this does NOT do:**

- Does not provide a finished admin app. Operator mounts these in their own LiveView routes.
- Does not handle authentication. Operator wires their own `ash_authentication` setup as the admin actor.
- Does not own routing or layout. Composable, not opinionated about app structure.

**Non-goals for v1:** real-time fleet maps, customizable dashboards beyond the provided panels, device console / SSH-like terminal.

### 5.8 `soot` (umbrella / meta-package)

- Pulls in all of the above with sensible defaults.
- `Soot.MQTT` and `Soot.ShadowStore` — the join between `ash_mqtt`'s runtime and `soot_core`: one supervised broker connection for the backend (broker user from configuration), the shadow listener over `SootCore.DeviceShadow`, the action listener (with a shared-subscription group when clustered), publication of desired state changed through `SootCore.Shadows.put_desired/3`, and `send_command`. The installer generates `<App>.Mqtt` around it.
- Mix tasks:
  - `mix soot.install` (run through `mix igniter.new ... --install soot`) — compose every library's installer into a Phoenix project and add what ties them together (device HTTPS listener, `<App>.Mqtt`, `/crl`, runtime configuration). This replaced the originally specified `mix soot.new` generator; see `UI-SPEC.md`.
  - `mix soot.broker.gen_config` — render EMQX and Mosquitto configuration from current resources, for devices identified by their certificate; `mix soot.broker.push_emqx` applies the EMQX rules to a running broker.
  - `mix soot.seed [--demo]` — default tenant and admin user, optionally a demo fleet.
  - `mix soot.demo` — spin up a demo with a couple of simulated devices for local development. *(Not built.)*
- Documentation:
  - Quickstart from clean repo to working mTLS + telemetry in <30 minutes.
  - Honest scaling cliff doc: "this topology serves N devices / M msg/sec; here's what to change at each ceiling."
  - Device-side integration guide (forward-looking, points at the contracts bundle).
  - Migration paths for breaking changes.

## 6. Device-Side

**Status:** implemented in `soot_device_protocol` (imperative layer) and `soot_device` (declarative layer). This section is the architecture; `DEVICE-SPEC.md` is the library-level specification.

### The imperative layer is the implementation; the declarative layer orchestrates it

The device-side stack is a single runtime with two ways to configure it.

The **imperative layer** (`soot_device_protocol`) contains the actual working code: enrollment, an MQTT client wrapper that handles reconnect, a shadow sync engine, a command dispatcher with correlation handling, a telemetry pipeline (numeric data stored on the device in Mobius, uploaded to the ingest endpoint as Arrow IPC batches), a contract bundle fetcher and reconciler. It exposes Elixir behaviors so each piece is replaceable, and it ships working default implementations of all of them. A developer using this layer writes plain Elixir/Nerves code that calls into these components, configures them with their device's specifics, and implements callbacks for application logic.

The **declarative layer** (`soot_device`) is a thin DSL surface that takes resource-style declarations and wires up the imperative components from them. It contains very little runtime code of its own — mostly compile-time generation that produces the same configuration and callback wiring the imperative user would have written by hand. A developer using this layer writes a Spark DSL module; the library expands it into calls into the imperative layer. It is also where the application-level telemetry decision is made: which streams are reported immediately and which are batched.

Both surfaces run **the same code paths on the device**. The DSL user simply didn't have to type as much. The imperative user has more flexibility to interpose custom behavior, swap component implementations, or handle edge cases the DSL doesn't anticipate. Neither user is "going around" the other; they're using the same machine through different interfaces.

This shape has consequences:

- The substantive engineering effort is in the imperative layer. The declarative layer is mostly DSL design and code generation.
- Mixing surfaces within a single device is fine and expected. A developer can declare 90% of their device with the DSL and drop into imperative calls for the 10% that needs custom handling.
- The protocol contract is enforced by the imperative layer's implementations, not by either surface independently. There is no way to use the framework and accidentally violate the protocol, because the only code that talks to the broker, the ingest endpoint, and the contract bundle is in the imperative layer.

### The protocol contract (enforced by the imperative layer)

The five behaviors any participating device honors:

1. **Identity:** operate with an mTLS cert from the framework's PKI. Honor enrollment flow on first boot; on MQTT be client id = device id, username = tenant id, as enrollment assigned them.
2. **Shadow:** subscribe to the desired and delta topics, publish the reported topic, ask for the desired state (`get`) on connect. Persistence of last-known shadow recommended but not required.
3. **Commands:** subscribe to command topics, dispatch to handlers, publish the reply of a `reply: true` command on the request's response topic with its correlation data.
4. **Telemetry:** produce Arrow IPC stream batches conforming to the active schema, include monotonic sequence numbers per stream, deliver them to the ingest endpoint, retry a batch unchanged. Keep data on the device during connectivity loss.
5. **Contract refresh:** poll for contract bundle changes, reconfigure on a new bundle (broker, topics, formats, schemas, trust chain). Handle schema-mismatch rejections from the ingest endpoint by fetching the new bundle.

The imperative layer ships working implementations of all five, exposed as behaviors so they can be replaced piecewise. The declarative layer wires them up from DSL declarations. A non-Elixir device implementation (C, Rust, embedded) consumes the contract bundle directly and implements these behaviors in its own runtime; it cannot use the imperative layer but it must honor the same five behaviors at the wire level.

### Device telemetry: Mobius on the device, Arrow on the wire

- **Mobius is the on-device store** for numeric data, sensor readings and device metrics alike. It is a small pure-Elixir round-robin store fed by ordinary `:telemetry` events, so it adds no NIF and little weight to a Nerves firmware, and it is how Nerves devices already measure themselves.
- **Aggregation happens on the device.** Mobius keeps tiered history (seconds, minutes, hours, days). A batched stream turns that history into one row per resolution window: last value, counter/sum increase, or summary statistic per field. This is what keeps bandwidth down, and it defines what survives a long outage: whatever resolution the store still holds for that period.
- **Batches are Arrow IPC streams**, built with a pure-Elixir Arrow library from the stream's schema descriptor in the contract bundle. The backend validates the body and inserts it into ClickHouse as `FORMAT ArrowStream`, so the device's encoding is the insert format.
- **The application layer decides what is immediate and what is batched.** In `soot_device` each stream is declared `report :batch` (rows derived from Mobius on an interval; the upload cursor advances only when the backend accepts a batch) or `report :immediate` (each row posted as it is reported, with a small bounded in-memory retry outbox that does not survive a restart). Event-shaped data that does not fit a metrics store uses the immediate mode.
- **Outages.** A batch stream's backlog is what Mobius still holds: with the default tiers per-minute data for 2 hours, hourly for 2 days, daily for 60 days. A one-minute stream catches up completely after an outage of up to 2 hours; a longer gap is filled with one row per hour, then one per day. Nothing is uploaded before the device's clock is set.
- **Trust rotation.** A device trusts the CA certificates in its firmware, for good, plus those in the trust chain of the last bundle it verified. A bundle signed by a trusted CA may introduce another; one signed by anyone else is rejected. CRLs are not checked on the device.
- **Device health** is watched on the device by MobiusSmarts over the same Mobius history, with a deliberately tame default configuration.

The telemetry pipeline is one of the imperative layer's components. The declarative layer's telemetry DSL configures it; an imperative user calls it directly with their own scheduling and source logic.

### Why we don't share resource code between backend and device

The backend `Device` is a row in Postgres with policies, multi-tenancy, and certificate relationships. The device's self-knowledge is "my serial, my cert, my current shadow." These look similar but have different lifecycles, different validation rules, and different access patterns. Sharing resource code creates coupling that hurts both sides.

What is shared is the **protocol and payload contract**, expressed as the contract bundle. The declarative surface generates local resources from the bundle; the imperative surface consumes the bundle directly through the contract refresh component. Neither imports backend resource code.

If we ever find we genuinely want to share resource code (after the device-side packages exist and we've felt the pain), we can extract. Premature sharing locks in the wrong abstraction.

## 7. Build Phases

**Status:** phases 1–6 are built; this section is kept as the record of how the work was cut. Follow-on backend work is in `SPEC-2.md`.

Each phase produces a working demo. Phases are sized to fit a single Claude Code instance unless noted.

### Phase 1 — `ash_pki` foundation

**Scope:**
- Resources: CertificateAuthority, Certificate, RevocationList.
- Software key strategy fully implemented.
- Strategy interface designed for `:pkcs11`, `:kms`, `:imported` (no implementations, just the behavior).
- Actions: issue, revoke, publish_crl, import_certificate (basic).
- `mix ash_pki.init` task.
- `AshPki.Plug.MTLS` for Bandit, with verify-fun integration.

**Demo target:** `mix ash_pki.init` from clean repo → working CA → issue a client cert → start a small Bandit endpoint that requires mTLS → connect with the issued cert → see the cert exposed as actor in an Ash policy.

**Non-goals:** HSM/PKCS#11, KMS, cross-CA federation, ACME, OCSP responder. Pre-provisioned import is stubbed at the action level but not exercised end-to-end.

**Owner:** Single instance. Blocks everything else.

### Phase 2 — `soot_core`

**Scope:**
- Resources: Tenant, SerialScheme, ProductionBatch, Device, EnrollmentToken.
- Device state machine with `AshStateMachine`.
- CSV import for ProductionBatch.
- `/enroll` endpoint.
- Multi-tenancy primitives (policy helpers, SAN/CN conventions).
- Shadow modeled as a related resource (not the MQTT shadow yet — that's Phase 3 — but the backend representation).

**Demo target:** create a tenant → define a serial scheme → import a batch CSV → simulate a device hitting `/enroll` with a bootstrap cert → see it transition to operational → query its shadow via Ash.

**Non-goals:** MQTT integration (Phase 3), telemetry (Phase 4), admin UI.

**Owner:** Single instance. Depends on Phase 1.

### Phase 3 — `ash_mqtt`

**Scope:**
- **Sub-phase 3a:** Resource extension and broker config generation. EMQX rule push via REST API; Mosquitto ACL file rendering. Schema validation hooks.
- **Sub-phase 3b:** Action invocation over MQTT (request/response with correlation). Shadow DSL with the four standard topics.

**Demo target:** declare a `Device.send_command` action exposed over MQTT → publish a command from a test client → see it execute through Ash with proper authorization based on publisher's cert → see shadow desired/reported reconciliation work end-to-end.

**Non-goals:** topic aliases, custom QoS flows, per-tenant broker isolation.

**Owner:** Can split between two instances (3a and 3b) sharing the `ash_mqtt` namespace; coordinate daily on the resource DSL. Depends on Phases 1 and 2.

### Phase 4 — `soot_telemetry`

**Scope:**
- Resources: Telemetry.Schema, Telemetry.Stream, Telemetry.IngestSession.
- Arrow schema DSL compiling to actual Arrow schema.
- `/ingest/:stream_name` endpoint, mTLS, Arrow IPC batches.
- ClickHouse DDL generator and migration tasks.
- Schema fingerprinting and version tracking.
- Sequence number replay protection.
- Per-device and per-tenant rate limits.
- Default authorization policies.

**Demo target:** declare a telemetry stream → run migration to create ClickHouse table → push Arrow batches from a test client over mTLS → query data in ClickHouse → trigger schema-mismatch rejection → see the rate limiter cut a misbehaving simulated device off cleanly.

**Non-goals:** segments (Phase 5), separate ingest service, automatic backfill, multi-region replication.

**Owner:** Single instance, but a meaty one. Depends on Phases 1 and 2. Can run in parallel with Phase 3 after Phase 2 lands (MQTT and Arrow ingest don't share much code, only the policy layer from `soot_core`).

### Phase 5 — `soot_segments`

**Scope:**
- Resources: Segment, SegmentVersion.
- Compilation to ClickHouse MVs / projections.
- Versioning and migration semantics with explicit (non-automatic) backfill.
- Query helpers including Cinder-friendly form.
- Mix tasks for migration generation and application.

**Demo target:** define a segment ("temperature sensors in tenant X, hourly p95") → see MV created → push telemetry → query the rollup → modify the segment definition → see new version created with date floor → run explicit backfill → see data populate.

**Non-goals:** cross-segment joins, ad-hoc segment UI.

**Owner:** Single instance. Depends on Phase 4.

### Phase 6 — Polish, contracts, admin, umbrella

**Scope:**
- `soot_contracts` — bundle generator, signed manifest, well-known endpoints, diff tooling.
- `soot_admin` — Cinder components for all resources; LiveView panels.
- `soot` — umbrella package, broker config templates, project installer (`mix soot.install`; originally specified as a `mix soot.new` generator), demo seed, scaling cliff documentation.
- HSM/PKCS#11 strategy in `ash_pki` (separate skill area, separate instance).
- Pre-provisioned cert import end-to-end in `ash_pki`.
- Verified-header plug variant for cloud LB termination.
- JWT-based identity escape hatch (alternative to mTLS) for environments without mTLS support.

**Demo target:** `mix igniter.new my_iot --with phx.new --install soot` → working project → operator plugs Cinder admin components into their LiveView app → admin can browse fleet, enroll devices, see telemetry stats, define segments → contract bundle served at well-known endpoint and consumable by a hand-written test device script.

**Owner:** Multiple instances in parallel — umbrella/admin/contracts can be one stream, HSM/import work is a separate skill area for a different instance.

## 8. Cross-Cutting Concerns

### Observability

- All ingest/auth/policy decisions emit `:telemetry` events with structured metadata.
- `IngestSession` and analogous resources give a queryable record of what's been happening in OLTP, alongside the OLAP telemetry data.
- Standard `:telemetry` handlers for OpenTelemetry integration in the umbrella. *(Not built.)*

### Audit

- Cert issuance, revocation, enrollment, quarantine actions all generate audit log entries via `ash_paper_trail` (recommended, opt-in).
- Contract bundle versions are signed and retained; operator can prove what contract was active at any past time.

### Testing infrastructure

- Each library ships test helpers for simulating devices: ephemeral CA, in-memory broker shim (or testcontainers), Arrow batch generators.
- Demo simulators in the umbrella for local-development volume testing. *(Not built; `scripts/e2e_device.exs` is a runnable device against a generated backend.)*

## 9. Open Questions (Defer)

These are explicitly *not* decided and should not block phase work. Revisit after Phase 4 lands.

- **CBOR vs JSON for MQTT control payloads.** Defaulting to JSON for now; CBOR support is a payload_format option but not the default.
- **Shadow conflict resolution semantics** beyond simple last-write-wins per attribute. AWS and Azure both have nuanced rules; we may not need to match either.
- **OTA integration** — assumed NervesHub. Sketched in `SPEC-2.md`; out of scope here.
- **Edge gateway pattern** — devices behind a gateway that aggregates and forwards. The contract model should accommodate this; defer concrete design.
- **Time sync** — devices with bad clocks. Dual timestamps (device-reported + server-ingest) are baked in; handling extreme skew is a future concern.

## 10. Handoff Notes for Phase Implementers

- **Read this entire spec before starting your phase.** The boundary decisions matter; don't redesign them inside your phase.
- **Each phase has a one-page scope/non-goals doc derived from sections 5 and 7.** Stick to it. If you find a non-goal becomes a blocker, raise it; do not silently in-scope it.
- **Multi-tenancy is in scope from Phase 2 onward, always.** Don't ship anything that bakes in single-tenant assumptions.
- **The contracts bundle is the device interface.** When in doubt about what to expose to devices, the answer is "put it in the bundle." When in doubt about how, the answer is "JSON manifest plus binary asset files."
- **mTLS is the default; document it as such.** Other auth modes are escape hatches in Phase 6.
- **Ash extensions and generators are the implementation pattern.** If you find yourself writing a runtime that bypasses Ash, stop and reconsider.
- **Test against EMQX *and* Mosquitto in CI.** The lean-default promise depends on Mosquitto working.
- **Document the scaling cliff as you build.** Each phase's docs should include "this works up to roughly X; beyond X here's what changes."
