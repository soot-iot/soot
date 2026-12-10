# Changelog

All notable changes to `soot` (the meta / umbrella package) are
documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the
project adheres to semantic versioning.

## [Unreleased]

Nothing has been released since 0.1.0; the package is used from GitHub
`main`. `mix soot.new`, the 0.1.0 project generator, is gone: projects
are created with `mix igniter.new ... --install soot` (`mix
soot.install`).

### Fixed — `mix soot.install` can be run a second time
- A second `mix soot.install --yes` on a project it had installed into
  replaced `config :ash, keyset_signing_secret:` in `config/dev.exs` and
  `config/test.exs` with new random values (`ash.install` writes one on
  every run) and appended a second `policy action(:register_admin)` to
  the generated `User`. The installer now puts back the secret the two
  files held before `ash.install` ran and adds the policy only to a
  `User` that has none on `:register_admin`. On an untouched generated
  project a second run changes nothing.
- `scripts/integration_e2e.sh`: `gen-backend` commits the generated
  project, runs `mix soot.install --yes` again and fails on any change.
- `docs/SPEC.md`, `docs/FIRST-DEVICE.md`: `unquarantine` returns a
  device to the state it was quarantined in (`soot_core`): one that had
  not enrolled goes back to `bootstrapped`, not to `operational`.

### Changed — the setup guide is no longer specific to one board
- The Raspberry Pi 3 A+ guide is now `docs/FIRST-DEVICE.md`, a general first
  device guide: the same backend steps, then the device either as a
  process on the build machine (new step 9a) or as firmware for any
  target of the generated project (step 9b: choosing `MIX_TARGET`,
  wired Ethernet or WiFi, build and burn). The Raspberry Pi 3 A+ no
  longer needs a `mix.exs` edit: `mix soot_device.install` adds the
  `rpi3a` target. The guide says what was run where: everything on the
  host and on a 3 A+, firmware builds only for the other targets.

### Changed — a dense admin UI with charts, a shadow panel and a segment page
- Through `soot_admin.install`, `mix soot.install` now generates an
  admin shell with a slim top bar and pages that use the whole window:
  compact tables with sticky headers that scroll inside their own box,
  the telemetry page one stream at a time with charts of its numeric
  columns (1 h / 6 h / 24 h / 7 d, a line per device), charts on the
  device page, a shadow panel there (desired next to reported, set a
  desired attribute, send a declared command; it says so when the
  backend has no MQTT connection), and a page per segment that charts
  its rollup. All styling is one stylesheet imported into
  `assets/css/app.css`. See the `soot_admin` CHANGELOG and its README
  ("Upgrading a generated project") for an existing project.
- `scripts/integration_e2e.sh`: `gen-backend` checks the generated
  project with `mix format --check-formatted`; `seed` checks that git
  sees nothing under `priv/pki`; `device-flow` checks the charts, the
  shadow panel and the segment page of the admin UI.
- The generated `phoenix_test` admin suite also mounts a segment page.
- The device and certificate tables read one page at a time: the
  primary read of `soot_core`'s Device and `ash_pki`'s Certificate
  resource now supports pagination (they used to load every row).

### Fixed
- The `install_soot` migration failed `mix format --check-formatted`
  in the generated project (`mix ash.codegen` formats what it writes
  once, and the formatter needs a second pass for a `references(...)`
  column). The installer now runs `mix format` over the migrations
  after the codegen.
- `mix soot.seed --demo` writes a `.gitignore` into its `--out`
  directory (bootstrap keys and enrollment tokens), and `mix
  ash_pki.init` one into `priv/pki`, so none of it is picked up by
  `git add .`. A project that already has `priv/pki` gets the file by
  running `mix ash_pki.init --out priv/pki` again (it reuses the CAs
  and keeps the server key).

### Added — admin UI that shows the data and acts on it
- `mix soot.install` now generates (through `soot_admin.install`) a
  telemetry page that reads the latest rows of every stream from
  ClickHouse, a page per device, and controls to quarantine,
  unquarantine and retire a device, revoke a certificate and pause or
  resume a stream. See the `soot_admin` CHANGELOG, also for how an
  existing generated project gets them.
- `docs/FIRST-DEVICE.md`: step 6 spells out the sign-in (magic link in
  `/dev/mailbox`), step 10 says what to look at in the admin UI once
  the device uploads and what Quarantine, Retire and Pause do to it.
- `scripts/integration_e2e.sh` `device-flow` ends by loading
  `/admin/telemetry` and the device's page as the signed-in admin and
  checking they show the uploaded rows and the operational device.
- The generated `phoenix_test` admin suite also mounts a device page.

### Added
- `mix soot.install --example` generates a segment,
  `<App>.Segments.CpuFiveMinute` (five-minute rollup of the `cpu`
  stream per tenant and device: average and p95 of `load_1m`, sample
  count), and lists it under `config :soot_segments, segments:`.
- `mix soot.clickhouse.migrate` runs `mix soot_telemetry.migrate` and
  then `mix soot_segments.migrate`. The README, the first-device guide
  and the integration test use the new segment migration, and
  `mix soot.contracts.build` without module names.

  A project generated before this gets the segment by hand: stop the
  server, `mix deps.update soot soot_core soot_telemetry soot_segments
  soot_contracts soot_admin ash_pki ash_mqtt`, create
  `lib/<app>/segments/cpu_five_minute.ex` (a module that does `use
  SootSegments.Segment.Definition`; the installer's version is in
  `lib/mix/tasks/soot.install.ex`), add `segments:
  [<App>.Segments.CpuFiveMinute]` to `config :soot_segments` in
  `config/config.exs`, and run `mix soot_segments.migrate`. It creates
  the table and view and rolls up the rows already in `telemetry_cpu`.
- `mix soot.install`, the composing igniter installer. On top of the
  per-library installers it generates the example MQTT resources
  (`--example`, default on: the domain `<App>.Devices` with a
  `DeviceShadow` and a `DeviceCommands` resource declaring a `ping`
  command, matching the device `soot_device.install` generates),
  `<App>.Mqtt` (see below), and `<App>.DeviceListener`, an HTTPS
  listener that asks for a client certificate (devices reach `/enroll`,
  `/ingest` and `/.well-known/soot/contract` there, default port 4443);
  mounts `/crl` (`AshPki.Plug.CRL`); writes into `config/runtime.exs`
  the broker address for the contract bundle (`config :soot_contracts,
  :broker`), `config :ash_pki, :crl_base_url`, the `/broker/auth`
  secret, the backend's MQTT connection, ClickHouse and listener
  settings; queues one migration, `install_soot`, for everything the
  composed installers generated; and turns the generated `User` into
  an admin-only actor (`:role`, `:tenant_id`, `:register_admin`,
  registration disabled).
- `Soot.MQTT` and `Soot.ShadowStore`, the backend's side of MQTT: one
  supervised broker connection (`emqtt`, now a dependency), the
  `AshMqtt.Shadow.Store` over `SootCore.Shadows` behind
  `AshMqtt.Runtime.ShadowListener`, the action listener (with a share
  group when configured), `publish_desired/2` as a
  `config :soot_core, :shadow_desired_subscribers` entry, and
  `send_command/6`. The application starts whether or not the broker is
  reachable. The generated `<App>.Mqtt` wraps it
  (`<App>.Mqtt.send_command/5`), configured from `SOOT_MQTT_URL`,
  `_USERNAME`, `_PASSWORD`, `_CA`, `_SHARE_GROUP`.
- `mix soot.seed`: default tenant (linked to its issuing CA) and admin
  user; with `--demo` a batch of devices, each `:bootstrapped` with a
  bootstrap certificate and a single-use enrollment token written to
  `priv/pki/devices/<serial>/`. It also publishes the issuing CA's
  first revocation list, so the CRL distribution point in issued
  certificates answers.
- `mix soot.broker.push_emqx`: loads the rendered EMQX rules into a
  running broker through `AshMqtt.BrokerConfig.EMQX.Api`.
- `mix soot.gen.phoenix_test`: a `phoenix_test` suite for a generated
  project; it now also sets `config :phoenix_test, endpoint:`.
- `--backend-user`, `--identity certificate|credentials`,
  `--omit-unenforceable`, `--acl-file`, `--password-file` and
  `--backend-listener` on `mix soot.broker.gen_config`.
- The integration test (`scripts/integration_e2e.sh`,
  `.github/workflows/integration.yml`): the README Quickstart against
  real Postgres, ClickHouse and EMQX / Mosquitto; the broker set up for
  client certificates by the generated backend's tasks (on EMQX with
  the HTTP authenticator asking the running backend's `/broker/auth`);
  the device runtime enrolling, fetching the contract, uploading Arrow
  telemetry that is read back from ClickHouse, and over MQTT with its
  enrolled certificate reporting shadow state into Postgres, receiving
  desired state and deltas and answering a command
  (`scripts/e2e_device.exs`); what another device's certificate can
  and cannot do on each broker; a backend restart (sequence high-water
  marks and shadow state survive); a Nerves firmware build.
- `docs/POLICY-SPEC.md`.

### Changed
- Elixir `~> 1.18`; developed and tested on Elixir 1.20.5 / OTP 29.1.3.
  Dependencies are on their current lines (Ash 3.39, igniter 0.9).
- `mix soot.broker.gen_config` writes `emqx_acl.conf` (EMQX
  authorization rules) instead of `emqx.json`, following `ash_mqtt`.
  Both ACLs are deny-by-default and, by default, take the device id
  from the client certificate's common name (`--identity
  certificate`). The bundled `mosquitto.conf` is the configuration
  that goes with that: a listener that requires a certificate and uses
  its common name as username, and a password listener for the
  backend.
- The example shadow declares `identify`, `firmware_version` and
  `uptime_s` (it used to declare `weather_*` keys no device handled)
  and lives in a domain of the application; `mix soot.seed --demo`
  seeds `{identify: false}` as desired state.
- `mix soot.install` no longer writes `config :ash_mqtt, broker_url /
  ca_path / cert_path / key_path` (`SOOT_BROKER_URL` and friends):
  nothing read them.
- The Quickstart needs `--install gettext@1.0.2,soot@...` (`cinder`
  requires `gettext ~> 1.0.0`); the `db_connection@2.9.0` pin is no
  longer needed and now breaks dependency resolution.
- `mix soot.install` passes `--example` only to the Soot installers
  (it used to make `ash.install` plant Ash's helpdesk example) and
  `--auth-strategy` only to the authentication installers; it no
  longer runs the seed itself, because the database does not exist
  yet at that point; and it runs `ash_postgres.install` on a fresh
  `phx.new` project instead of skipping it.
- The generated magic-link sign-in action is rewritten to the `:read`
  form whatever `ash_authentication` generated inside it.
- `mix soot.seed` writes to the resource modules registered under
  `config :soot_core` / `config :ash_pki` (the Postgres-backed ones in
  an installed project) and fails loudly when a row cannot be created.
- The design documents moved from the repository root to `docs/`
  (`docs/SPEC.md`, `docs/POLICY-SPEC.md`, `docs/GENERATOR-SPEC.md`, …),
  with an index in `docs/README.md`. Each one states what is
  implemented and what is planned.
- The specs describe device telemetry as built: numeric data is stored
  on the device in Mobius, aggregated there, and uploaded as Arrow IPC
  batches; each stream is declared batched or immediate in
  `soot_device`. The backend reaches ClickHouse through the `:ch`
  driver only. Workflow monitors (planned) keep their sliding windows
  in plain process memory.
- The integration test brokers require client certificates from
  devices and deny by default; the workflow runs on every push and
  pull request.
- CI runs on `ubuntu-24.04` (the `quicer` NIF behind `emqtt` does not
  build with GCC 15).

### Removed
- `mix soot.new` and its templates.
- `mix soot.seed --simulator`, which only printed log lines.
- The `req` dependency (the EMQX push uses `ash_mqtt`'s client).
- `QUALITY-REVIEW.md` and `PROBLEMS.md`: their findings are fixed or
  recorded in the relevant spec's status notes.

## [0.1.0] - 2026-04-26

### Added
- Initial Phase 6 release: `mix soot.new` project generator,
  `mix soot.broker.gen_config` Mosquitto+EMQX config wrapper,
  deployment runbook in `README.md`, scaling-cliff documentation
  in `docs/SCALING.md`.
