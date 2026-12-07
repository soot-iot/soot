# Soot

IoT framework on Ash.

Design documents live under [`docs/`](docs/README.md); each one states
at the top what is implemented and what is planned.

* [`docs/SPEC.md`](docs/SPEC.md) — backend v0.1 (implemented).
* [`docs/SPEC-2.md`](docs/SPEC-2.md) — backend roadmap: hardening, OTA,
  scale-out seams (mostly planned).
* [`docs/UI-SPEC.md`](docs/UI-SPEC.md) — installer + admin UI design
  (igniter installers on top of `phx.new`).
* [`docs/GENERATOR-SPEC.md`](docs/GENERATOR-SPEC.md) — what each
  installer generates.
* [`docs/DEVICE-SPEC.md`](docs/DEVICE-SPEC.md) — device-side libraries
  (`soot_device_protocol`, `soot_device`).
* [`docs/POLICY-SPEC.md`](docs/POLICY-SPEC.md) — authorization policy
  model (Device/System/User actors, default policies, no-bypass lint).
* [`docs/INTEGRATION-SPEC.md`](docs/INTEGRATION-SPEC.md) — the
  end-to-end integration test.
* [`docs/WORKFLOW-SPEC.md`](docs/WORKFLOW-SPEC.md) — workflow engine
  (planned; nothing built).
* [`docs/SCALING.md`](docs/SCALING.md) — single-node ceilings and the
  seams that lift each one.

The framework is split across several repositories. The `ash_*`
libraries stand on their own; the `soot_*` libraries build on them.
This repository is the top of the stack: the installer that composes
all of them into a Phoenix project, a few mix tasks, the end-to-end
test and the design documents.

| Repository | What it is |
|---|---|
| [`ash_pki`](https://github.com/soot-iot/ash_pki) | CA hierarchy, certificate issuance and revocation, CRLs, the mTLS plug |
| [`soot_core`](https://github.com/soot-iot/soot_core) | Tenants, serial schemes, production batches, devices and their state machine, enrollment tokens, `/enroll` |
| [`ash_mqtt`](https://github.com/soot-iot/ash_mqtt) | MQTT topics, actions and shadows declared on Ash resources; Mosquitto and EMQX ACL generators; runtime client |
| [`soot_telemetry`](https://github.com/soot-iot/soot_telemetry) | Telemetry stream DSL, schema fingerprints, `/ingest`, ClickHouse DDL and writer |
| [`soot_segments`](https://github.com/soot-iot/soot_segments) | Materialized rollups over telemetry |
| [`soot_contracts`](https://github.com/soot-iot/soot_contracts) | Signed contract bundles served at `/.well-known/soot/contract` |
| [`soot_admin`](https://github.com/soot-iot/soot_admin) | Admin LiveViews |
| [`ash_jwt`](https://github.com/soot-iot/ash_jwt) | JWT bearer-token plug; standalone, not pulled in by `soot` |
| [`soot_device_protocol`](https://github.com/soot-iot/soot_device_protocol) | Device runtime: enrollment, contract refresh, MQTT, shadow, commands, telemetry stored in Mobius and uploaded as Arrow |
| [`soot_device`](https://github.com/soot-iot/soot_device) | Declarative device definition on top of `soot_device_protocol` |
| `soot` (this repository) | `mix soot.install`, `mix soot.seed`, `mix soot.broker.gen_config`, `mix soot.broker.push_emqx`, `mix soot.gen.phoenix_test`, the integration test, [`docs/`](docs/README.md) |

Nothing here is released on Hex; every library is used from GitHub
`main`.

## Quickstart

This generates a Phoenix project with the whole backend installed and
takes it to the point where a device can enroll and upload telemetry.
[`scripts/integration_e2e.sh`](scripts/integration_e2e.sh) runs exactly
these commands in CI.

You need Elixir 1.18 or later (CI uses 1.20.5 on OTP 29), and
reachable from your machine: Postgres (the generated `config/dev.exs`
expects `postgres:postgres@localhost:5432`), ClickHouse (HTTP on 8123)
and, for MQTT, Mosquitto or EMQX. `docker compose -f
scripts/docker-compose.base.yml -f scripts/docker-compose.emqx.yml up
-d --wait` from a checkout of this repository starts all three the way
the integration test uses them; that ClickHouse has its own user and
database, so with it run the commands below with `SOOT_CH_USER=soot
SOOT_CH_PASSWORD=soot SOOT_CH_DATABASE=telemetry` exported.

```sh
mix archive.install hex igniter_new
mix archive.install hex phx_new

mix igniter.new my_iot --with phx.new \
    --install gettext@1.0.2,soot@github:soot-iot/soot \
    --yes
cd my_iot

mix ash.setup                      # create the database, run the migrations
mix ash_pki.init --out priv/pki    # root + intermediate CA, server certificate
mix soot.seed --demo               # tenant, admin user, five devices ready to enroll
mix phx.server
```

`gettext@1.0.2` is there because `cinder` (the admin tables) requires
`gettext ~> 1.0.0` while `phx.new` locks 1.1. The pin has to be on the
command line: dependency resolution fails before the installer is
fetched.

The app now serves:

* `http://localhost:4000/sign-in`. Request a magic link for
  `admin@example.com`; in dev the email is at
  `http://localhost:4000/dev/mailbox`. Public registration is off:
  users are created by `mix soot.seed` or by an existing admin.
* `http://localhost:4000/admin`, the admin UI, for signed-in admins.
* `https://localhost:4443`, the same endpoint over TLS, asking for a
  client certificate. `/enroll`, `/ingest/<stream>` and
  `/.well-known/soot/contract` only answer there, to a certificate
  issued by your PKI. This is `MyIot.DeviceListener`, a second
  listener in the supervision tree; it starts once
  `priv/pki/server_chain.pem` exists (restart the app after
  `mix ash_pki.init`), and `SOOT_DEVICE_PORT`, `SOOT_TLS_CERT`,
  `SOOT_TLS_KEY` and `SOOT_TLS_CA` override its defaults in
  `config/runtime.exs`. Links the app generates (the magic-link email)
  keep pointing at the plain HTTP endpoint.

Three more steps before a device has something to talk to. The module
names are the ones the installer generated; adjust them when you add
streams or MQTT resources.

```sh
# 1. ClickHouse tables for the telemetry streams listed in config/config.exs
mix soot_telemetry.migrate

# 2. The contract bundle devices fetch: topics, stream schemas, trust chain
mix soot.contracts.build --signing-ca intermediate \
    --mqtt MyIot.Devices.DeviceShadow \
    --stream MyIot.Telemetry.Cpu --stream MyIot.Telemetry.Memory \
    --stream MyIot.Telemetry.Disk --stream MyIot.Telemetry.OutdoorTemperature

# 3. Broker ACLs (see "MQTT broker" below)
mix soot.broker.gen_config --out priv/broker \
    --resource MyIot.Devices.DeviceShadow --backend-user backend
```

The app reads its ClickHouse connection from `SOOT_CH_URL` (default
`http://localhost:8123`), `SOOT_CH_DATABASE` (`default`),
`SOOT_CH_USER` (`default`) and `SOOT_CH_PASSWORD`; `mix
soot_telemetry.migrate` uses the same settings.

### Enrolling a device

`mix soot.seed --demo` leaves five devices (`DEMO-0001` ...) in state
`:bootstrapped` and writes what each one needs to enroll to
`priv/pki/devices/<serial>/`:

    bootstrap.cert.pem   bootstrap.key.pem   enrollment_token

A device presents the bootstrap certificate to
`https://<host>:4443/enroll` together with the token and a CSR, and
gets its operational certificate back; the token works once. With the
operational certificate it fetches the contract bundle and posts
telemetry as Arrow IPC to `/ingest/<stream>`. On the device that is
[`soot_device_protocol`](https://github.com/soot-iot/soot_device_protocol);
[`scripts/e2e_device.exs`](scripts/e2e_device.exs) is a complete,
runnable example of it against this backend, and the device needs
`priv/pki/root_ca.pem` and `priv/pki/intermediate_ca.pem` as its trust
certificates.

### What the installer does

`mix igniter.install soot` (which `igniter.new --install soot` runs)
composes, in order: `ash`, `ash_postgres`, `ash_phoenix`,
`ash_authentication` (magic link by default, `--auth-strategy` to
change), `ash_authentication_phoenix`, `cinder`, `ash_pki`,
`soot_core`, `ash_mqtt`, `soot_telemetry`, `soot_segments`,
`soot_contracts` and `soot_admin`. Each of those generates its own
resources and mounts its own routes; see their READMEs. On top of that
`soot.install` itself:

* with `--example` (the default; `--no-example` turns it off) asks the
  Soot installers for their example resources and generates
  `<App>.Devices.DeviceShadow`, an MQTT shadow resource;
* generates `<App>.DeviceListener`, the HTTPS listener for devices
  described above;
* writes the broker, ClickHouse and device-listener settings into
  `config/runtime.exs`, all read from the environment;
* gives the generated `User` a `:role`, a `:tenant_id` and a
  `:register_admin` action, and disables public registration.

`mix soot.gen.phoenix_test` adds a small `phoenix_test` suite (home
page, sign-in page, admin pages) to the generated project; run it with
`mix test --only phoenix_test`.

## MQTT broker

Topics, actions and shadows are declared on Ash resources
(`ash_mqtt`). `mix soot.broker.gen_config` renders the broker
authorization for them:

```sh
mix soot.broker.gen_config --out priv/broker \
    --resource MyIot.Devices.DeviceShadow --backend-user backend
# priv/broker/mosquitto.acl    Mosquitto acl_file
# priv/broker/mosquitto.conf   listener config around it (mutual TLS on 8883)
# priv/broker/emqx_acl.conf    EMQX authorization rules

mix soot.broker.push_emqx --url http://localhost:18083 \
    --api-key "$EMQX_API_KEY" --api-secret "$EMQX_API_SECRET"
```

`push_emqx` loads `emqx_acl.conf` into a running EMQX 5.x / 6.x: it
replaces the content of the broker's `file` authorization source over
the REST API (`AshMqtt.BrokerConfig.EMQX.Api`). For Mosquitto, point
`acl_file` at `mosquitto.acl` and reload.

The rules allow a client the declared topics with **its username as
the tenant id and its client id as the device id**, and nothing else;
`--backend-user` names a username that may use every topic, which the
backend's own connection needs. The example shadow is `:device_owned`:
a device reads `.../shadow/desired` and writes `.../shadow/reported`
for itself only.

The rules are only as good as the broker's authentication: it has to
make sure a client cannot pick another tenant's username or another
device's client id. Enrollment issues the operational certificate with
subject `/O=<tenant id>/CN=<device id>`, and
[`soot_core`'s "MQTT identity"](https://github.com/soot-iot/soot_core#mqtt-identity)
describes how a broker ties the two together:

* **EMQX**: its HTTP authenticator asks the backend at
  `/broker/auth` (`SootCore.Plug.BrokerAuth`, mounted by the installer)
  whether the certificate belongs to the username and client id the
  client claims. Set `SOOT_BROKER_AUTH_SECRET` and configure the
  authenticator as that section describes.
* **Mosquitto** has no step that sees the certificate together with
  the username and client id. The bundled `mosquitto.conf` requires a
  certificate from your PKI, which keeps strangers out, but any
  enrolled device can claim any tenant and device id: treat a
  Mosquitto deployment as one trust zone.

The integration test checks the ACLs themselves, with test users
authenticated by password; it does not run a broker with client
certificates.

## Integration test

[`scripts/integration_e2e.sh`](scripts/integration_e2e.sh) is what
`.github/workflows/integration.yml` runs on every push and pull
request, once with EMQX and once with Mosquitto. From a checkout:

```sh
./scripts/integration_e2e.sh all       # everything, including a firmware build
SKIP_FIRMWARE=1 ./scripts/integration_e2e.sh all
./scripts/integration_e2e.sh teardown
```

| Stage | What it proves |
|---|---|
| `setup` | Postgres, ClickHouse and the broker start (`docker compose`) |
| `gen-backend` | the Quickstart's `mix igniter.new ... --install soot` works from nothing and the result compiles without warnings |
| `seed` | `ash.setup`, `ash_pki.init`, `soot.seed --demo`, `soot_telemetry.migrate`, `soot.contracts.build` and `soot.broker.gen_config` all run against real services |
| `backend-tests` | `mix soot.gen.phoenix_test` and the generated project's test suite |
| `start-backend` | the app boots; the device listener refuses a client without a certificate; the seeded admin signs in by magic link (taken from `/dev/mailbox`) and `/admin` renders |
| `device-flow` | `soot_device_protocol` enrolls with a seeded bootstrap certificate and token, verifies the contract bundle, uploads an immediate stream and a Mobius-backed batch stream with its Arrow encoder, and the rows are read back from ClickHouse; the token cannot be reused |
| `broker-acl` | the generated ACL, loaded into the real broker (EMQX: `mix soot.broker.push_emqx`), lets a device use its own shadow topics and blocks another device's, another tenant's, undeclared topics and anonymous clients |
| `gen-device` | the device Quickstart below, and the generated device project's host tests |
| `build-firmware` | `mix firmware` for `qemu_aarch64` |

Not covered: the firmware is built but not booted, and devices do not
connect to the broker with their certificates (see "MQTT broker").

Each stage can be run on its own, in order. Generated projects are
left in `/tmp/soot_e2e/{my_iot,my_device}`.

| Variable | Default | |
|---|---|---|
| `SOOT_E2E_TMP` | `/tmp/soot_e2e` | working directory |
| `SOOT_E2E_BROKER` | `emqx` | or `mosquitto` |
| `SOOT_E2E_REF` | `main` | git ref of `soot` to install |
| `SOOT_E2E_SOOT_SOURCE` | | igniter source instead, e.g. `path:/abs/checkout` for unpushed changes |
| `SOOT_DEVICE_E2E_REF`, `SOOT_DEVICE_PROTOCOL_E2E_REF` | `main` | git refs of the device libraries |
| `SKIP_FIRMWARE` | | `1` skips `gen-device` and `build-firmware` |
| `SOOT_E2E_KEEP_TMP` | | `1` keeps the working directory on `teardown` |
| `SOOT_E2E_POSTGRES_PORT`, `_CH_HTTP_PORT`, `_CH_TCP_PORT`, `_MQTT_PORT`, `_EMQX_DASH_PORT`, `_BACKEND_PORT`, `_DEVICE_PORT` | 5432, 8123, 9000, 1883, 18083, 4000, 4443 | host ports; `setup` refuses to start on a port that is in use |

## Device-side Quickstart (Nerves)

```sh
mix archive.install hex igniter_new
mix archive.install hex nerves_bootstrap

mix igniter.new my_device --with nerves.new \
    --install soot_device@github:soot-iot/soot_device \
    --yes
cd my_device
mix test                           # host build and tests

export MIX_TARGET=qemu_aarch64
mix deps.get
mix firmware                       # a cold build downloads the Nerves system
```

`soot_device.install` generates the device module (identity, shadow,
commands, telemetry) and wires it into the supervision tree; see the
[`soot_device` README](https://github.com/soot-iot/soot_device) for the
DSL and for how to point it at a backend.

## After a change

| Change | Run again |
|---|---|
| New or revoked device certificate, new tenant, new device | nothing; these are rows |
| Topic, action or shadow declaration | `mix soot.broker.gen_config` (and load it into the broker), `mix soot.contracts.build` |
| Telemetry stream added or its fields changed | list it under `config :soot_telemetry, streams:`, `mix soot_telemetry.migrate`, `mix soot.contracts.build`, restart |
| Segment definition | `mix soot_segments.gen_migrations` and apply; `mix soot_segments.gen_backfill` if history is needed |
| CA rotated | `mix soot.contracts.build` |
| A new Postgres-backed resource | list it in one of your domains, `mix ash.codegen <name>`, `mix ash.migrate` |

Devices learn about a new bundle on their next contract poll; an
upload with an outdated schema fingerprint is answered `409` and makes
the device fetch the bundle at once.

Things to know before production:

* Stream, schema and ingest-session rows of `soot_telemetry` are kept
  in memory (streams and schemas are rebuilt from the stream modules
  at boot). The per-device sequence high-water mark therefore starts
  over when the app restarts.
* `mix soot_telemetry.migrate` only adds (tables, columns, TTL); a
  removed or retyped column is reported and left to you.
* [`docs/SCALING.md`](docs/SCALING.md) lists the single-node limits.

## Working on this repository

```sh
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
mix credo --strict
mix sobelow
mix test
mix dialyzer
```

The installer tests run every composed installer against an in-memory
project (`Igniter.Test`), except the two `ash_authentication`
installers, which cannot run there; those are covered by the
integration test.
