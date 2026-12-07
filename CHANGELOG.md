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

### Added
- `mix soot.install`, the composing igniter installer. On top of the
  per-library installers it generates an example MQTT shadow resource
  (`--example`, default on), generates `<App>.DeviceListener`, an HTTPS
  listener that asks for a client certificate (devices reach `/enroll`,
  `/ingest` and `/.well-known/soot/contract` there, default port 4443),
  writes broker, ClickHouse and listener settings into
  `config/runtime.exs`, and turns
  the generated `User` into an admin-only actor (`:role`, `:tenant_id`,
  `:register_admin`, registration disabled).
- `mix soot.seed`: default tenant (linked to its issuing CA) and admin
  user; with `--demo` a batch of devices, each `:bootstrapped` with a
  bootstrap certificate and a single-use enrollment token written to
  `priv/pki/devices/<serial>/`.
- `mix soot.broker.push_emqx`: loads the rendered EMQX rules into a
  running broker through `AshMqtt.BrokerConfig.EMQX.Api`.
- `mix soot.gen.phoenix_test`: a `phoenix_test` suite for a generated
  project; it now also sets `config :phoenix_test, endpoint:`.
- `--backend-user` on `mix soot.broker.gen_config`.
- The integration test (`scripts/integration_e2e.sh`,
  `.github/workflows/integration.yml`): the README Quickstart against
  real Postgres, ClickHouse and EMQX / Mosquitto; the device runtime
  enrolling, fetching the contract and uploading Arrow telemetry that
  is read back from ClickHouse (`scripts/e2e_device.exs`); the
  generated ACL enforced by the broker; a Nerves firmware build.
- `docs/POLICY-SPEC.md`.

### Changed
- Elixir `~> 1.18`; developed and tested on Elixir 1.20.5 / OTP 29.1.3.
  Dependencies are on their current lines (Ash 3.39, igniter 0.9).
- `mix soot.broker.gen_config` writes `emqx_acl.conf` (EMQX
  authorization rules) instead of `emqx.json`, following `ash_mqtt`.
  Both ACLs are deny-by-default and bind the username to the tenant
  and the client id to the device.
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
- The integration test brokers require authentication and deny by
  default; the workflow runs on every push and pull request.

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
