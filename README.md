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
| [`soot_core`](https://github.com/soot-iot/soot_core) | Tenants, serial schemes, production batches, devices and their state machine, device shadows, enrollment tokens, `/enroll`, `/broker/auth` |
| [`ash_mqtt`](https://github.com/soot-iot/ash_mqtt) | MQTT topics, actions, commands and shadows declared on Ash resources; Mosquitto and EMQX ACL and authentication generators; runtime client and listeners |
| [`soot_telemetry`](https://github.com/soot-iot/soot_telemetry) | Telemetry stream DSL, schema fingerprints, `/ingest`, ClickHouse DDL and writer |
| [`soot_segments`](https://github.com/soot-iot/soot_segments) | Materialized rollups over telemetry |
| [`soot_contracts`](https://github.com/soot-iot/soot_contracts) | Signed contract bundles served at `/.well-known/soot/contract` |
| [`soot_admin`](https://github.com/soot-iot/soot_admin) | Admin LiveViews |
| [`ash_jwt`](https://github.com/soot-iot/ash_jwt) | JWT bearer-token plug; standalone, not pulled in by `soot` |
| [`soot_device_protocol`](https://github.com/soot-iot/soot_device_protocol) | Device runtime: enrollment, contract refresh, MQTT, shadow, commands, telemetry stored in Mobius and uploaded as Arrow |
| [`soot_device`](https://github.com/soot-iot/soot_device) | Declarative device definition on top of `soot_device_protocol` |
| `soot` (this repository) | `mix soot.install`, `mix soot.seed`, `mix soot.broker.gen_config`, `mix soot.broker.push_emqx`, `mix soot.gen.phoenix_test`, `Soot.MQTT` (the backend's MQTT side), the integration test, [`docs/`](docs/README.md) |

Nothing here is released on Hex; every library is used from GitHub
`main`.

## Quickstart

This generates a Phoenix project with the whole backend installed and
takes it to the point where a device can enroll and upload telemetry.
[`scripts/integration_e2e.sh`](scripts/integration_e2e.sh) runs exactly
these commands in CI.

You need Elixir 1.18 or later (CI uses 1.20.5 on OTP 29). The MQTT
client (`emqtt`) is built without its QUIC transport, so there is no
NIF to compile. Reachable from your machine: Postgres (the generated `config/dev.exs`
expects `postgres:postgres@localhost:5432`), ClickHouse (HTTP on 8123)
and an MQTT broker, Mosquitto or EMQX. `docker compose -f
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
fetched. cinder accepts gettext 1.1 on its `0.18-stable` branch
(not released yet); drop the pin once cinder 0.18.2 is on Hex.

The app now serves:

* `http://localhost:4000/sign-in`. Request a magic link for
  `admin@example.com`; in dev the email is at
  `http://localhost:4000/dev/mailbox`. Public registration is off:
  users are created by `mix soot.seed` or by an existing admin.
* `http://localhost:4000/admin`, the admin UI, for signed-in admins:
  the fleet tables; `/admin/telemetry`, one stream at a time, with
  charts of its values over the last hour to week and the rows arriving
  in ClickHouse (refreshed every five seconds); a page per device
  (state, shadow, certificates, uploads, charts and latest rows)
  reached from its serial; and a page per segment that charts its
  rollup. Its controls quarantine, unquarantine and retire a device,
  revoke a certificate, pause or resume a stream, set a desired shadow
  attribute and send a declared command, as the signed-in user. See the
  [`soot_admin` README](https://github.com/soot-iot/soot_admin).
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

Two more steps before a device has something to send telemetry to
(MQTT has its own section, "MQTT broker", below). Neither needs module
names: they work on what `config/config.exs` lists and the
application's Ash domains declare.

```sh
# 1. ClickHouse: a table per telemetry stream (config :soot_telemetry,
#    streams:), then the segments that roll them up (config
#    :soot_segments, segments:). The same as running
#    `mix soot_telemetry.migrate` and `mix soot_segments.migrate`.
mix soot.clickhouse.migrate

# 2. The contract bundle devices fetch: broker address, topics, commands,
#    shadow, stream schemas, trust chain
mix soot.contracts.build --signing-ca intermediate
```

Both ClickHouse tasks can be run at any time and report `up to date`
when there is nothing to do. With `--example` (the default) the
installer generates one segment, `<App>.Segments.CpuFiveMinute`: a
five-minute rollup of the `cpu` stream per device, in the table
`segment_cpu_five_minute_v1`. `mix soot.contracts.build` prints the
streams and MQTT resources it bundled; `--stream` and `--mqtt` name
others.

The app reads its ClickHouse connection from `SOOT_CH_URL` (default
`http://localhost:8123`), `SOOT_CH_DATABASE` (`default`),
`SOOT_CH_USER` (`default`) and `SOOT_CH_PASSWORD`; the migration tasks
use the same settings. The bundle names the
broker devices connect to from `SOOT_BROKER_HOST` (`localhost`) and
`SOOT_BROKER_PORT` (`8883`).

### Enrolling a device

`mix soot.seed --demo` leaves five devices (`DEMO-0001` ...) in state
`:bootstrapped` and writes what each one needs to enroll to
`priv/pki/devices/<serial>/`:

    bootstrap.cert.pem   bootstrap.key.pem   enrollment_token

A device presents the bootstrap certificate to
`https://<host>:4443/enroll` together with the token and a CSR, and
gets back its operational certificate and who it is (`device_id`,
`tenant_id`); the token works once. With the operational certificate
it fetches the contract bundle, posts telemetry as Arrow IPC to
`/ingest/<stream>`, and connects to the broker the bundle names. On the
device that is
[`soot_device_protocol`](https://github.com/soot-iot/soot_device_protocol);
[`scripts/e2e_device.exs`](scripts/e2e_device.exs) is a complete,
runnable example of it against this backend, and the device needs
`priv/pki/root_ca.pem` and `priv/pki/intermediate_ca.pem` as its trust
certificates.

The certificates name a CRL distribution point,
`<SOOT_CRL_BASE_URL>/<ca id>.crl` (default
`http://localhost:4000/crl`), which the app serves. `mix soot.seed`
publishes the first list; after revoking a certificate, and at least
once a week, publish again:

```elixir
AshPki.revocation_list().publish(ca.id, actor: AshPki.Actors.system(:crl_publisher))
```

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
  Soot installers for their example resources and generates the domain
  `<App>.Devices` with `<App>.Devices.DeviceShadow` (an MQTT shadow:
  `identify`, `firmware_version`, `uptime_s`) and
  `<App>.Devices.DeviceCommands` (a `ping` command), which is what the
  device generated by `mix soot_device.install` expects;
* generates `<App>.Mqtt`, the backend's own MQTT connection (see "The
  backend on MQTT" below), and registers it under
  `config :soot_core, :shadow_desired_subscribers`;
* generates `<App>.DeviceListener`, the HTTPS listener for devices
  described above;
* mounts `/crl` (`AshPki.Plug.CRL`) and sets
  `config :ash_pki, :crl_base_url`, so issued certificates name a CRL
  distribution point that exists;
* writes into `config/runtime.exs`, all read from the environment: the
  broker address for the contract bundle (`config :soot_contracts,
  :broker`), the backend's MQTT connection, the `/broker/auth` secret,
  ClickHouse and the device listener;
* folds the migrations the composed installers would each generate
  into one, `install_soot`;
* gives the generated `User` a `:role`, a `:tenant_id` and a
  `:register_admin` action, and disables public registration.

What the composed installers generate, for orientation: the domains
`<App>.Pki`, `<App>.Fleet`, `<App>.Telemetry`, `<App>.Contracts` and
`<App>.SootSegmentsResources` with their Postgres resources, the
`:device_mtls` router pipeline (`AshPki.Plug.MTLS`, then
`SootCore.Plug.MTLS.Resolver`) in front of `/enroll`, `/ingest` and
`/.well-known/soot/contract`, and `POST /broker/auth`.

`mix soot.gen.phoenix_test` adds a small `phoenix_test` suite (home
page, sign-in page, admin pages) to the generated project; run it with
`mix test --only phoenix_test`.

## MQTT broker

Topics, actions, commands and shadows are declared on Ash resources
(`ash_mqtt`). A device connects to the broker with the operational
certificate enrollment issued it, MQTT username = its tenant id,
client id = its device id; the certificate's subject says the same
(`/O=<tenant id>/CN=<device id>`). Three things have to be in place on
the broker, and each comes out of a task.

**1. Authorization: the generated ACL.**

```sh
mix soot.broker.gen_config --out priv/broker --backend-user backend \
    --resource MyIot.Devices.DeviceShadow --resource MyIot.Devices.DeviceCommands
# priv/broker/emqx_acl.conf    EMQX authorization rules
# priv/broker/mosquitto.acl    Mosquitto acl_file
# priv/broker/mosquitto.conf   the Mosquitto configuration that goes with it
```

The rules allow a device the declared topics for its own tenant and
device id and nothing else (the example shadow and command are
`:device_owned`: a device reads `.../shadow/desired`, writes
`.../shadow/reported` and answers `.../cmd/ping` for itself only);
`--backend-user` names a user that may use every topic, which the
backend's own connection needs. By default they take the device id
from the certificate's common name (`--identity certificate`).

Without `--resource` the task takes every resource of the project's
domains that carries an MQTT declaration. For a Mosquitto that reads
its files from a directory of its own (a container), `--broker-dir`,
`--server-cert` and `--server-key` make `--out` that directory,
complete with `mosquitto.conf`, the ACL, the CA certificates and the
server certificate; [docs/FIRST-DEVICE.md](docs/FIRST-DEVICE.md) step 5
uses it that way, and `mix help soot.broker.gen_config` has the
options.

**2. Authentication: binding username and client id to the
certificate.** The rules are only as good as this step.

* **EMQX.** The TLS listener requires a client certificate from your
  CA, and an HTTP authenticator asks the backend whether the
  certificate belongs to the username and client id the client claims
  (`POST /broker/auth`, `SootCore.Plug.BrokerAuth`, mounted by the
  installer; it answers `allow` only for an operational device of an
  active tenant presenting its current certificate):

  ```sh
  export SOOT_BROKER_AUTH_SECRET=...   # at least 32 bytes; the backend reads it too
  mix ash_mqtt.gen.emqx_auth --auth-url http://backend.internal:4000/broker/auth \
      --secret "$SOOT_BROKER_AUTH_SECRET" \
      --cacertfile /opt/emqx/etc/soot/ca.pem \
      --certfile /opt/emqx/etc/soot/server.pem --keyfile /opt/emqx/etc/soot/server.key
  # priv/broker/emqx_auth.hocon: include it from emqx.conf, or on a running broker:
  emqx ctl conf load /opt/emqx/etc/soot/emqx_auth.hocon
  mix ash_mqtt.push.emqx_auth --auth-url http://backend.internal:4000/broker/auth \
      --secret "$SOOT_BROKER_AUTH_SECRET" \
      --url http://localhost:18083 --api-key "$EMQX_API_KEY" --api-secret "$EMQX_API_SECRET"
  mix soot.broker.push_emqx --url http://localhost:18083 \
      --api-key "$EMQX_API_KEY" --api-secret "$EMQX_API_SECRET"
  ```

  `push.emqx_auth` moves the authenticator to the front of the chain;
  `push_emqx` loads `emqx_acl.conf` into the broker's `file`
  authorization source. `ca.pem` is `priv/pki/trust_bundle.pem`. With
  this an enrolled device connects only as itself; a second device's
  certificate under the first one's client id, a certificate with
  another tenant as username, and a bootstrap certificate are all
  refused. Keep in mind: EMQX treats an unreachable or failing
  endpoint as "ask the next authenticator", so nothing after it may
  admit devices (the built-in database holds only the backend's user),
  anonymous access stays off, and the broker must reach `/broker/auth`
  over a path devices cannot use or over TLS. The check happens when a
  client connects; an open session outlives a quarantined device until
  it reconnects or is kicked. EMQX also keeps the endpoint's answer
  for a minute (`authentication_settings.node_cache`, on by default in
  EMQX 6.3), so a device that was let in less than a minute before it
  was quarantined can still reconnect during that minute.

* **Mosquitto** cannot ask anyone and has no setting that ties the
  client id to a certificate. The generated `mosquitto.conf` requires a
  client certificate from your CA on port 8883 and takes the username
  from its common name (`use_identity_as_username`), and the ACL is
  written against that. What this enforces: a client reaches only the
  topics that carry the device id of its certificate, whatever client
  id and username it sends. What it does not: the client id is free
  (a device can connect under another's client id and take over its
  session, though not its topics); the tenant segment of a topic is not
  bound (a device can publish its own shadow report under another
  tenant's prefix; the backend drops such a report because the device
  is not in that tenant); every certificate of the CA connects,
  bootstrap certificates included, and reaches nothing; and a
  quarantined or retired device is only kept out by a CRL you give the
  broker (`crlfile`). `:tenant_isolated` declarations cannot be
  rendered for it at all. Use it for a single tenant, or accept those
  limits.

**3. The broker's own certificate.** Devices verify the broker against
the host name the contract bundle gives them (`SOOT_BROKER_HOST`), so
issue its server certificate for that name:

```sh
mix ash_pki.gen.cert --issuer intermediate --template server --name broker \
    --subject "/CN=mqtt.example.com" --san dns:mqtt.example.com --out priv/broker/certs
```

and give the broker that certificate followed by
`priv/pki/intermediate_ca.pem` as its chain.

### The backend on MQTT

`<App>.Mqtt` (generated; `Soot.MQTT` underneath) is the backend's own
connection to the broker. It starts when `SOOT_MQTT_URL` is set
(`mqtt://host:1883` or `mqtts://host:8883`) and the endpoint serves,
connects as `SOOT_MQTT_USERNAME` (default `backend`) with
`SOOT_MQTT_PASSWORD`, and keeps trying in the background when the
broker is away; the application starts either way.

* **Shadows.** What a device publishes on `.../shadow/reported` is
  stored in its `SootCore.DeviceShadow` row; the device is sent the
  delta to its desired state and is answered when it asks for it.
  Change the desired state with

  ```elixir
  SootCore.Shadows.put_desired(device.id, %{"identify" => true}, actor: admin)
  ```

  and it is published to the device at once (`<App>.Mqtt` is
  registered under `config :soot_core, :shadow_desired_subscribers`).
  A device that was offline asks for the desired state when it
  connects.
* **Commands** are things the device does, declared with `command`
  (an `action` is the reverse: a request the device sends and the
  backend serves):

  ```elixir
  MyIot.Mqtt.send_command(MyIot.Devices.DeviceCommands, :ping, device)
  #=> {:ok, "pong"} | {:error, :timeout} | {:error, :disconnected}
  ```

* **Actions** declared on the listed resources are served.

The resources are listed under `config :my_iot, MyIot.Mqtt, resources:`
in `config/config.exs`. On more than one node set
`SOOT_MQTT_SHARE_GROUP` to the same value everywhere, so each action
request is served once; on Mosquitto, which does not check who joins a
share group, it must be a long random secret. The backend's listener
on the broker (the plain one in the examples above) should not be
reachable by devices.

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
| `gen-backend` | the Quickstart's `mix igniter.new ... --install soot` works from nothing and the result compiles without warnings; a second `mix soot.install --yes` on that project changes nothing |
| `seed` | `ash.setup` (two migrations, `install_soot` and its extensions), `ash_pki.init`, `soot.seed --demo`, `soot_telemetry.migrate`, `soot_segments.migrate` (and a second run that reports `up to date`), a broker certificate from `ash_pki.gen.cert`, `soot.contracts.build` (the bundle carries `broker.json` and the `ping` command), `soot.broker.gen_config` and `ash_mqtt.gen.emqx_auth` all run against real services |
| `backend-tests` | `mix soot.gen.phoenix_test` and the generated project's test suite |
| `start-backend` | the app boots; the device listener refuses a client without a certificate; `/broker/auth` needs its secret; `/crl` serves a CRL signed by the intermediate CA; the seeded admin signs in by magic link (taken from `/dev/mailbox`) and `/admin` renders |
| `broker-setup` | the broker takes the generated configuration. EMQX: `emqx ctl conf load` of `emqx_auth.hocon` (mutual TLS listener trusting the fleet's CA), `ash_mqtt.push.emqx_auth` pointing at the running backend's `/broker/auth`, `soot.broker.push_emqx`, the backend's user in the built-in database. Mosquitto: the generated `mosquitto.conf` and ACL. Then the backend, started before the broker would let it in, connects by itself |
| `device-flow` | `soot_device_protocol`, started as one supervisor: enrolls with a seeded bootstrap certificate and token; verifies the contract bundle; its certificate's CRL distribution point serves a CRL; uploads an immediate stream and a Mobius-backed batch stream with its Arrow encoder and the rows are read back from ClickHouse; the generated cpu segment has rolled up every row of `telemetry_cpu`; connects to the broker the bundle names with its operational certificate; its shadow report lands in `device_shadows` in Postgres; a desired state set with `SootCore.Shadows.put_desired` as the seeded admin reaches it, and the delta while it has not applied it; it answers a `ping` sent with `MyIot.Mqtt.send_command`; the token cannot be reused. A second enrolled device's certificate: on EMQX refused under the first device's client id, under another tenant's username, and (a bootstrap certificate) altogether, and as itself confined to its own topics; on Mosquitto admitted under any client id but blocked from every topic that does not carry its own device id. Then the backend is restarted: a device that lost its sequence counters has its next row stored once, above the earlier high-water mark; shadow state is still there and commands work again; finally the signed-in admin's `/admin/telemetry` shows the uploaded rows with the device's serial and a chart with something drawn, `/admin/devices/<id>` shows the device operational with its certificate, ingest sessions, charts, controls and its shadow as the device reported it (with the backend connected to the broker), and `/admin/segments/cpu_five_minute` charts the rollup |
| `gen-device` | the device Quickstart below, and the generated device project's host tests |
| `build-firmware` | a demo device's credentials and the backend's address go into the device project as [docs/FIRST-DEVICE.md](docs/FIRST-DEVICE.md) says; `mix firmware` for `qemu_aarch64`; the release holds `emqtt` and no `quicer` |
| `qemu-flow` | that firmware, booted in QEMU (`mix nerves.gen.qemu`), with the generated `soot_device` module: enrolls, connects to the broker over mutual TLS with its operational certificate, its shadow report (`firmware_version`, `uptime_s`) reaches the backend, a desired `identify` set on the backend is applied and reported back, `ping` is answered, an immediate row arrives in ClickHouse; killed seconds after enrolling and started again it is the same device, connected, uploading and answering, and its first cpu batch arrives; on EMQX a quarantined device is refused by the broker (once EMQX's one-minute authentication cache has run out) and admitted again once released |

Not covered: a physical board; the admin UI's shadow controls (the
stage calls what they call); a broker that is away when the device
boots or restarts under it (run by hand, see the guide); an action
served by the backend over MQTT, CBOR payloads, certificate renewal, a
revoked certificate at the broker, and more than one backend node.

Each stage can be run on its own, in order. Generated projects are
left in `/tmp/soot_e2e/{my_iot,my_device}`.

| Variable | Default | |
|---|---|---|
| `SOOT_E2E_TMP` | `/tmp/soot_e2e` | working directory |
| `SOOT_E2E_BROKER` | `emqx` | or `mosquitto` |
| `SOOT_E2E_REF` | `main` | git ref of `soot` to install |
| `SOOT_E2E_SOOT_SOURCE` | | igniter source instead, e.g. `path:/abs/checkout` for unpushed changes |
| `SOOT_DEVICE_E2E_REF`, `SOOT_DEVICE_PROTOCOL_E2E_REF` | `main` | git refs of the device libraries |
| `SKIP_FIRMWARE` | | `1` skips `gen-device`, `build-firmware` and `qemu-flow` |
| `SKIP_QEMU` | | `1` skips `qemu-flow` (it needs `qemu-system-aarch64`) |
| `SOOT_E2E_KEEP_TMP` | | `1` keeps the working directory on `teardown` |
| `SOOT_E2E_POSTGRES_PORT`, `_CH_HTTP_PORT`, `_CH_TCP_PORT`, `_MQTT_PORT`, `_MQTTS_PORT`, `_EMQX_DASH_PORT`, `_BACKEND_PORT`, `_DEVICE_PORT`, `_QEMU_SSH_PORT` | 5432, 8123, 9000, 1883, 8883, 18083, 4000, 4443, 10022 | host ports; `setup` refuses to start on a port that is in use |

## Device-side Quickstart (Nerves)

For a complete walkthrough, backend and broker on your own machine and
one device enrolling with it, uploading telemetry and on MQTT with its
shadow and a command (a Nerves board, the firmware in QEMU, or a
process on the same machine), see
[docs/FIRST-DEVICE.md](docs/FIRST-DEVICE.md).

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

`soot_device.install` generates the device module (identity, a shadow
with `identify`, a `ping` command, the example telemetry streams: the
counterparts of what `mix soot.install --example` declares in the
backend) and wires it into the supervision tree. MQTT is on: the device
connects to the broker the contract names, with the certificate
enrollment issued it, and the MQTT client comes with the library (no
NIF, nothing to add). See the
[`soot_device` README](https://github.com/soot-iot/soot_device) for the
DSL and for how to point it at a backend.

## After a change

| Change | Run again |
|---|---|
| New or revoked device certificate, new tenant, new device | nothing; these are rows |
| Topic, action, command or shadow declaration | list a new resource under `config :my_iot, MyIot.Mqtt, resources:`, `mix soot.broker.gen_config` (and load it into the broker), `mix soot.contracts.build`, restart |
| Telemetry stream added or its fields changed | list it under `config :soot_telemetry, streams:`, `mix soot_telemetry.migrate`, `mix soot.contracts.build`, restart |
| Segment added or its definition changed | list a new one under `config :soot_segments, segments:`, `mix soot_segments.migrate`. A changed definition becomes a new version with its own table (`..._v2`), filled from the rows already in the stream's table; `--drop-old-views` stops the old version collecting |
| Segment paused, resumed or retired (`SegmentRow` actions, admin UI) | `mix soot_segments.migrate` drops or re-creates its view |
| CA rotated | `mix soot.contracts.build` (sign with the old CA a bundle that lists both, then switch), the broker's `cacertfile` |
| Certificate revoked | `AshPki.revocation_list().publish/2` (the HTTP endpoints refuse it at once without that) |
| A new Postgres-backed resource | list it in one of your domains, `mix ash.codegen <name>`, `mix ash.migrate` |

Devices learn about a new bundle on their next contract poll; an
upload with an outdated schema fingerprint is answered `409` and makes
the device fetch the bundle at once.

Things to know before production:

* Stream, schema and ingest-session rows of `soot_telemetry` are
  Postgres tables of the generated app (`telemetry_streams`,
  `telemetry_schemas`, `telemetry_ingest_sessions`). The per-device
  sequence high-water mark survives a restart and holds across nodes;
  the integration test restarts the backend to check it.
* Revocation lists are not published on a schedule; see "Enrolling a
  device".
* In `:prod` the app does not boot without `SOOT_BROKER_AUTH_SECRET`
  (`config/runtime.exs`, written by `soot_core.install`), also when
  the broker is Mosquitto and never asks; and `SOOT_CRL_BASE_URL` and
  `SOOT_BROKER_HOST` must name what devices and brokers can reach, as
  their defaults point at `localhost`.
* `mix soot_telemetry.migrate` only adds (tables, columns, TTL); a
  removed or retyped column is reported and left to you.
* `mix soot_segments.migrate` fills a new segment from its stream's
  table and says whether it could do so exactly. On a table that is
  written to without pause, or on replicated ClickHouse, it may not be
  able to; the [`soot_segments` README](https://github.com/soot-iot/soot_segments)
  lists the cases.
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
