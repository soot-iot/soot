#!/usr/bin/env bash
# End-to-end integration test for the Soot framework.
#
# Body of `.github/workflows/integration.yml` and the local reproducer.
# It runs the commands of the README's Quickstart against real
# Postgres, ClickHouse and an MQTT broker (EMQX or Mosquitto), then
# drives the generated backend with the real device runtime.
#
#   ./scripts/integration_e2e.sh [stage]
#
# Stages (`all` runs them in this order):
#
#   setup          docker compose up (postgres, clickhouse, broker)
#   gen-backend    mix igniter.new my_iot --with phx.new --install gettext@1.0.2,soot@...
#   seed           ash.setup, ash_pki.init, soot.seed --demo,
#                  soot_telemetry.migrate (ClickHouse tables),
#                  soot.contracts.build, soot.broker.gen_config
#   backend-tests  mix soot.gen.phoenix_test + mix test in the generated app
#   start-backend  mix phx.server in the background; sign in as the seeded
#                  admin by magic link and load /admin
#   device-flow    scripts/e2e_device.exs: enroll, fetch the contract,
#                  upload Arrow batches, read them back from ClickHouse
#   broker-acl     load the generated ACL into the broker and check that
#                  a device reaches its own topics and nobody else's
#   gen-device     mix igniter.new my_device --with nerves.new
#                  --install soot_device@..., then its host test suite
#   build-firmware MIX_TARGET=qemu_aarch64 mix firmware
#   stop-backend   stop the background backend
#   teardown       docker compose down -v, remove the working directory
#
# What is not covered: the firmware is built but not booted, and the
# brokers authenticate test users by password rather than by client
# certificate (see docs/INTEGRATION-SPEC.md).
#
# Environment (all optional):
#
#   SOOT_E2E_TMP          working directory. Default /tmp/soot_e2e
#   SOOT_E2E_BROKER       emqx (default) or mosquitto
#   SOOT_E2E_REF          git ref of soot to install. Default main
#   SOOT_E2E_SOOT_SOURCE  igniter source for soot, overriding the ref,
#                         e.g. path:/abs/checkout to test unpushed changes
#   SOOT_DEVICE_E2E_REF   git ref of soot_device. Default main
#   SOOT_DEVICE_PROTOCOL_E2E_REF  git ref of soot_device_protocol used by
#                         the device-flow stage. Default main
#   SKIP_FIRMWARE         1 skips gen-device and build-firmware in `all`
#   SOOT_E2E_KEEP_TMP     1 keeps the working directory on teardown
#   SOOT_E2E_*_PORT       host ports: POSTGRES (5432), CH_HTTP (8123),
#                         CH_TCP (9000), MQTT (1883), EMQX_DASH (18083),
#                         BACKEND (4000), DEVICE (4443)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TMP="${SOOT_E2E_TMP:-/tmp/soot_e2e}"
BACKEND_DIR="$TMP/my_iot"
DEVICE_DIR="$TMP/my_device"
BACKEND_PIDFILE="$TMP/backend.pid"
BACKEND_LOG="$TMP/backend.log"

BROKER="${SOOT_E2E_BROKER:-emqx}"

case "$BROKER" in
  emqx|mosquitto) ;;
  *) echo "SOOT_E2E_BROKER must be emqx or mosquitto, got: $BROKER" >&2; exit 2 ;;
esac

SOOT_REF="${SOOT_E2E_REF:-main}"
SOOT_SOURCE="${SOOT_E2E_SOOT_SOURCE:-github:soot-iot/soot@$SOOT_REF}"
SOOT_DEVICE_REF="${SOOT_DEVICE_E2E_REF:-main}"

export SOOT_E2E_POSTGRES_PORT="${SOOT_E2E_POSTGRES_PORT:-5432}"
export SOOT_E2E_MQTT_PORT="${SOOT_E2E_MQTT_PORT:-1883}"
export SOOT_E2E_EMQX_DASH_PORT="${SOOT_E2E_EMQX_DASH_PORT:-18083}"
export SOOT_E2E_CH_HTTP_PORT="${SOOT_E2E_CH_HTTP_PORT:-8123}"
export SOOT_E2E_CH_TCP_PORT="${SOOT_E2E_CH_TCP_PORT:-9000}"
export SOOT_E2E_BACKEND_PORT="${SOOT_E2E_BACKEND_PORT:-4000}"
export SOOT_E2E_DEVICE_PORT="${SOOT_E2E_DEVICE_PORT:-4443}"

# ClickHouse user and database as provisioned by docker-compose.base.yml.
CH_USER=soot
CH_PASSWORD=soot
CH_DATABASE=telemetry

# What the generated backend's config/runtime.exs reads. Exported for
# every mix task in the generated app, not only the server: they all
# boot the application, which starts the ClickHouse writer.
export SOOT_CH_URL="http://localhost:$SOOT_E2E_CH_HTTP_PORT"
export SOOT_CH_USER="$CH_USER"
export SOOT_CH_PASSWORD="$CH_PASSWORD"
export SOOT_CH_DATABASE="$CH_DATABASE"
export SOOT_DEVICE_PORT="$SOOT_E2E_DEVICE_PORT"

# EMQX REST API key, provisioned from scripts/emqx_api_keys.
EMQX_URL="http://localhost:$SOOT_E2E_EMQX_DASH_PORT"
EMQX_KEY=soot_e2e
EMQX_SECRET=soot_e2e_secret

# MQTT test users. The generated ACL takes the username as the tenant
# and the client id as the device.
BACKEND_USER=backend
BACKEND_PASSWORD=backend-secret
DEVICE_PASSWORD=device-secret
OTHER_TENANT=00000000-0000-4000-8000-00000000beef

# Explicit project name: the default (the compose files' directory name,
# `scripts`) is shared with any other checkout that keeps compose files
# in a `scripts/` directory.
COMPOSE_ARGS=(-p soot_e2e -f "$SCRIPT_DIR/docker-compose.base.yml" -f "$SCRIPT_DIR/docker-compose.$BROKER.yml")
BROKER_CONTAINER="soot_e2e_$BROKER"

STREAMS=(MyIot.Telemetry.Cpu MyIot.Telemetry.Memory MyIot.Telemetry.Disk MyIot.Telemetry.OutdoorTemperature)
SHADOW=MyIot.Devices.DeviceShadow

log()  { printf '[soot-e2e %s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
fail() { log "FAIL: $*"; exit 1; }

stream_args() { printf -- '--stream %s ' "${STREAMS[@]}"; }

psql_value() {
  PGPASSWORD=postgres psql -h 127.0.0.1 -p "$SOOT_E2E_POSTGRES_PORT" -U postgres -d my_iot_dev -tAc "$1"
}

clickhouse_client() {
  docker exec -i soot_e2e_clickhouse clickhouse-client \
    --user "$CH_USER" --password "$CH_PASSWORD" --database "$CH_DATABASE" "$@"
}

# --------------------------------------------------------------------
# setup
# --------------------------------------------------------------------
stage_setup() {
  log "=== setup (broker=$BROKER) ==="

  for tool in mix elixir docker psql curl; do
    command -v "$tool" >/dev/null || fail "missing tool: $tool"
  done

  mkdir -p "$TMP"

  check_port() {
    local port="$1" name="$2" override="$3"
    if (echo > "/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      fail "port $port ($name) already in use; export $override=<free port> and re-run"
    fi
  }
  check_port "$SOOT_E2E_POSTGRES_PORT" "postgres"   "SOOT_E2E_POSTGRES_PORT"
  check_port "$SOOT_E2E_MQTT_PORT"     "mqtt"       "SOOT_E2E_MQTT_PORT"
  check_port "$SOOT_E2E_CH_HTTP_PORT"  "clickhouse" "SOOT_E2E_CH_HTTP_PORT"
  check_port "$SOOT_E2E_CH_TCP_PORT"   "clickhouse" "SOOT_E2E_CH_TCP_PORT"

  log "starting docker services (postgres, clickhouse, $BROKER)"
  docker compose "${COMPOSE_ARGS[@]}" up -d --wait

  if [[ "$BROKER" == emqx ]]; then
    log "waiting for the EMQX REST API"
    for _ in $(seq 1 60); do
      curl -sf -u "$EMQX_KEY:$EMQX_SECRET" "$EMQX_URL/api/v5/authorization/sources" >/dev/null && break
      sleep 1
    done
  fi

  log "services up"
}

# --------------------------------------------------------------------
# gen-backend: README "Quickstart", first command
# --------------------------------------------------------------------
stage_gen_backend() {
  log "=== gen-backend ==="

  rm -rf "$BACKEND_DIR"
  mkdir -p "$TMP"
  cd "$TMP"

  log "mix igniter.new my_iot --with phx.new --install gettext@1.0.2,soot@$SOOT_SOURCE --yes"
  mix igniter.new my_iot \
      --with phx.new \
      --install "gettext@1.0.2,soot@$SOOT_SOURCE" \
      --yes

  cd "$BACKEND_DIR"

  if [[ "$SOOT_E2E_POSTGRES_PORT" != "5432" ]]; then
    log "pointing config/dev.exs and config/test.exs at Postgres port $SOOT_E2E_POSTGRES_PORT"
    sed -i "s/hostname: \"localhost\",/hostname: \"localhost\",\n  port: $SOOT_E2E_POSTGRES_PORT,/" \
        config/dev.exs config/test.exs
  fi

  log "mix compile --warnings-as-errors (generated project)"
  mix compile --warnings-as-errors
}

# --------------------------------------------------------------------
# seed: the rest of the README Quickstart
# --------------------------------------------------------------------
stage_seed() {
  log "=== seed ==="
  cd "$BACKEND_DIR"

  log "mix ash.setup"
  mix ash.setup

  log "mix ash_pki.init --out priv/pki"
  mix ash_pki.init --out priv/pki
  split_glued_pem_bundles

  log "mix soot.seed --demo"
  mix soot.seed --demo

  log "mix soot_telemetry.migrate"
  mix soot_telemetry.migrate
  [[ "$(clickhouse_client -q "SELECT count() FROM system.tables WHERE database = '$CH_DATABASE' AND name LIKE 'telemetry_%'")" == "${#STREAMS[@]}" ]] \
    || fail "mix soot_telemetry.migrate did not create the ${#STREAMS[@]} telemetry tables in ClickHouse database $CH_DATABASE"

  log "mix soot.contracts.build"
  # shellcheck disable=SC2046
  mix soot.contracts.build --signing-ca intermediate --mqtt "$SHADOW" $(stream_args)

  log "mix soot.broker.gen_config"
  mix soot.broker.gen_config --out priv/broker --resource "$SHADOW" --backend-user "$BACKEND_USER"

  [[ "$(psql_value "SELECT count(*) FROM devices WHERE state = 'bootstrapped'")" == "5" ]] \
    || fail "expected 5 bootstrapped demo devices in Postgres"
  [[ -s priv/pki/devices/DEMO-0001/enrollment_token ]] \
    || fail "soot.seed --demo did not write enrollment material"
}

# `mix ash_pki.init` (ash_pki) writes server_chain.pem and
# trust_bundle.pem by concatenating two PEM blocks; with a Postgres
# data layer the stored PEM has no trailing newline, the blocks end up
# on one line (`-----END CERTIFICATE----------BEGIN CERTIFICATE-----`)
# and TLS libraries read only the first certificate. Split them again
# until ash_pki writes a separator. No-op on well-formed files.
split_glued_pem_bundles() {
  for file in priv/pki/server_chain.pem priv/pki/trust_bundle.pem; do
    if grep -q -- '-----END CERTIFICATE----------BEGIN CERTIFICATE-----' "$file"; then
      log "WORKAROUND: splitting glued PEM blocks in $file"
      sed -i 's/-----END CERTIFICATE----------BEGIN CERTIFICATE-----/-----END CERTIFICATE-----\n-----BEGIN CERTIFICATE-----/' "$file"
    fi
  done
}

# --------------------------------------------------------------------
# backend-tests: the generated project's own tests
# --------------------------------------------------------------------
stage_backend_tests() {
  log "=== backend-tests ==="
  cd "$BACKEND_DIR"

  log "mix soot.gen.phoenix_test --yes"
  mix soot.gen.phoenix_test --yes

  log "mix test (generated project, including the phoenix_test suite)"
  MIX_ENV=test mix test --include phoenix_test
}

# --------------------------------------------------------------------
# start-backend / stop-backend
# --------------------------------------------------------------------
stage_start_backend() {
  log "=== start-backend ==="
  cd "$BACKEND_DIR"

  if [[ -f "$BACKEND_PIDFILE" ]] && kill -0 "$(cat "$BACKEND_PIDFILE")" 2>/dev/null; then
    log "backend already running (pid $(cat "$BACKEND_PIDFILE"))"
    return 0
  fi

  log "mix phx.server (http :$SOOT_E2E_BACKEND_PORT, device https :$SOOT_E2E_DEVICE_PORT)"
  PORT="$SOOT_E2E_BACKEND_PORT" nohup mix phx.server >"$BACKEND_LOG" 2>&1 &
  echo $! > "$BACKEND_PIDFILE"

  for _ in $(seq 1 120); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:$SOOT_E2E_BACKEND_PORT/" 2>/dev/null || true)"
    if [[ "$code" =~ ^[23] ]]; then
      log "backend up (pid $(cat "$BACKEND_PIDFILE"))"
      check_backend_surface
      return 0
    fi
    sleep 1
  done

  tail -50 "$BACKEND_LOG" >&2 || true
  fail "backend did not respond within 120s"
}

# What the README says about the running app, checked from outside.
check_backend_surface() {
  local base="http://localhost:$SOOT_E2E_BACKEND_PORT"
  local device="https://localhost:$SOOT_E2E_DEVICE_PORT"
  local ca="$BACKEND_DIR/priv/pki/root_ca.pem"
  local code

  code="$(curl -s -o /dev/null -w '%{http_code}' "$base/sign-in")"
  [[ "$code" == 200 ]] || fail "GET /sign-in answered $code, expected 200"

  code="$(curl -s -o /dev/null -w '%{http_code}' "$base/admin")"
  [[ "$code" == 302 ]] || fail "GET /admin without a session answered $code, expected a 302 to sign-in"

  code="$(curl -s -o /dev/null -w '%{http_code}' --cacert "$ca" "$device/.well-known/soot/contract")"
  [[ "$code" == 403 ]] || fail "contract endpoint without a client certificate answered $code, expected 403"

  log "backend surface ok: /sign-in 200, /admin 302, device listener refuses clients without a certificate"

  check_magic_link_sign_in "$base"
}

# The sign-in the README describes, with curl standing in for the
# browser: request a magic link for the seeded admin, take it from the
# dev mailbox, confirm it, and load the admin UI with the session.
check_magic_link_sign_in() {
  local base="$1" jar="$TMP/signin.cookies" page="$TMP/signin.html" csrf code link token

  hidden() { grep -o "name=\"$1\"[^>]*value=\"[^\"]*\"" "$page" | head -1 | sed 's/.*value="//; s/"$//'; }

  rm -f "$jar"
  curl -s -c "$jar" "$base/sign-in" > "$page"
  csrf="$(grep -o 'name="csrf-token" content="[^"]*"' "$page" | sed 's/.*content="//; s/"$//')"

  code="$(curl -s -b "$jar" -c "$jar" -o /dev/null -w '%{http_code}' -X POST "$base/auth/user/magic_link/request" \
    --data-urlencode "_csrf_token=$csrf" --data-urlencode 'user[email]=admin@example.com')"
  [[ "$code" == 302 ]] || fail "requesting a magic link answered $code, expected 302"

  link=""
  for _ in $(seq 1 10); do
    link="$(curl -s "$base/dev/mailbox/json" | grep -o "$base/magic_link/[A-Za-z0-9._-]*" | head -1 || true)"
    [[ -n "$link" ]] && break
    sleep 1
  done
  [[ -n "$link" ]] || fail "no magic-link email for admin@example.com pointing at $base in /dev/mailbox"

  curl -s -b "$jar" -c "$jar" "$link" > "$page"
  csrf="$(hidden _csrf_token)"
  token="$(hidden 'user\[token\]')"
  [[ -n "$csrf" && -n "$token" ]] || fail "the magic-link page has no sign-in form"

  code="$(curl -s -b "$jar" -c "$jar" -o /dev/null -w '%{http_code}' -X POST "$base/auth/user/magic_link" \
    --data-urlencode "_csrf_token=$csrf" --data-urlencode "user[token]=$token")"
  [[ "$code" == 302 ]] || fail "confirming the magic link answered $code, expected 302"

  code="$(curl -s -b "$jar" -o "$page" -w '%{http_code}' "$base/admin")"
  [[ "$code" == 200 ]] && grep -q 'Soot Admin' "$page" && grep -q 'admin@example.com' "$page" \
    || fail "GET /admin after signing in answered $code or did not render the admin UI"

  log "admin@example.com signed in by magic link and /admin renders"
}

stage_stop_backend() {
  log "=== stop-backend ==="
  if [[ -f "$BACKEND_PIDFILE" ]]; then
    pid="$(cat "$BACKEND_PIDFILE")"
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" || true
      sleep 1
      kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$BACKEND_PIDFILE"
  fi
}

# --------------------------------------------------------------------
# device-flow: enrollment through ClickHouse with the device runtime
# --------------------------------------------------------------------
stage_device_flow() {
  log "=== device-flow ==="
  local serial=DEMO-0001

  SOOT_E2E_DEVICE_URL="https://localhost:$SOOT_E2E_DEVICE_PORT" \
  SOOT_E2E_DEVICE_DIR="$BACKEND_DIR/priv/pki/devices/$serial" \
  SOOT_E2E_TRUST_DIR="$BACKEND_DIR/priv/pki" \
  SOOT_E2E_CH_URL="http://$CH_USER:$CH_PASSWORD@localhost:$SOOT_E2E_CH_HTTP_PORT" \
  SOOT_E2E_CH_DATABASE="$CH_DATABASE" \
  SOOT_E2E_DEVICE_STORAGE="$TMP" \
    elixir "$SCRIPT_DIR/e2e_device.exs"

  local state
  state="$(psql_value "SELECT state FROM devices WHERE serial = '$serial'")"
  [[ "$state" == operational ]] || fail "device $serial is '$state' in Postgres, expected operational"

  local with_cert
  with_cert="$(psql_value "SELECT count(*) FROM devices WHERE serial = '$serial' AND operational_certificate_id IS NOT NULL")"
  [[ "$with_cert" == 1 ]] || fail "device $serial has no operational certificate on file"

  log "device $serial is operational in Postgres"
}

# --------------------------------------------------------------------
# broker-acl: the generated rules, enforced by the real broker
# --------------------------------------------------------------------
mqtt_client() {
  # Runs mosquitto_pub / mosquitto_sub inside the broker's network namespace.
  docker run --rm --network "container:$BROKER_CONTAINER" \
    "${MOSQUITTO_IMAGE:-eclipse-mosquitto:2.1.4-alpine}" "$@"
}

# listen <user> <password> <clientid> <topic> <outfile>: wait up to 6s for one message.
listen() {
  mqtt_client mosquitto_sub -h 127.0.0.1 -p 1883 -u "$1" -P "$2" -i "$3" -t "$4" -q 1 -C 1 -W 6 \
    > "$5" 2>/dev/null &
}

publish() {
  mqtt_client mosquitto_pub -h 127.0.0.1 -p 1883 -u "$1" -P "$2" -i "$3" -t "$4" -m "$5" -q 1 \
    >/dev/null 2>&1 || true
}

# expect <delivered|blocked> <label> <sub user> <sub pw> <sub clientid> <pub user> <pub pw> <pub clientid> <topic>
expect() {
  local want="$1" label="$2" out payload
  out="$(mktemp "$TMP/mqtt.XXXXXX")"
  payload="e2e-$RANDOM-$RANDOM"

  listen "$3" "$4" "$5" "$9" "$out"
  local sub=$!
  sleep 2
  publish "$6" "$7" "$8" "$9" "$payload"
  wait "$sub" 2>/dev/null || true

  local got=blocked
  grep -q "$payload" "$out" && got=delivered
  rm -f "$out"

  [[ "$got" == "$want" ]] || fail "broker ACL: $label: expected $want, was $got"
  log "  ok ($want): $label"
}

provision_broker() {
  local tenant="$1" pair code
  cd "$BACKEND_DIR"

  case "$BROKER" in
    emqx)
      for pair in "$BACKEND_USER:$BACKEND_PASSWORD" "$tenant:$DEVICE_PASSWORD" "$OTHER_TENANT:$DEVICE_PASSWORD"; do
        code="$(curl -s -o /dev/null -w '%{http_code}' -u "$EMQX_KEY:$EMQX_SECRET" \
          -H 'content-type: application/json' \
          -d "{\"user_id\":\"${pair%%:*}\",\"password\":\"${pair#*:}\"}" \
          "$EMQX_URL/api/v5/authentication/password_based%3Abuilt_in_database/users")"
        [[ "$code" == 201 || "$code" == 409 ]] || fail "could not create EMQX user ${pair%%:*} (HTTP $code)"
      done

      log "mix soot.broker.push_emqx"
      mix soot.broker.push_emqx --url "$EMQX_URL" --api-key "$EMQX_KEY" --api-secret "$EMQX_SECRET"

      curl -sf -u "$EMQX_KEY:$EMQX_SECRET" "$EMQX_URL/api/v5/authorization/sources/file" \
        | grep -q 'shadow/reported' || fail "EMQX file authorization source does not hold the pushed rules"
      ;;
    mosquitto)
      log "installing priv/broker/mosquitto.acl and the test users, then SIGHUP"
      docker cp priv/broker/mosquitto.acl "$BROKER_CONTAINER:/mosquitto/config/acl"
      for pair in "$BACKEND_USER:$BACKEND_PASSWORD" "$tenant:$DEVICE_PASSWORD" "$OTHER_TENANT:$DEVICE_PASSWORD"; do
        docker exec "$BROKER_CONTAINER" mosquitto_passwd -b /mosquitto/config/passwd "${pair%%:*}" "${pair#*:}"
      done
      docker exec "$BROKER_CONTAINER" sh -c \
        'chown mosquitto:mosquitto /mosquitto/config/acl /mosquitto/config/passwd && chmod 0600 /mosquitto/config/acl /mosquitto/config/passwd && kill -HUP 1'
      sleep 1
      ;;
  esac
}

stage_broker_acl() {
  log "=== broker-acl ($BROKER) ==="

  local tenant d1 d2
  tenant="$(psql_value "SELECT id FROM tenants WHERE slug = 'default'")"
  d1="$(psql_value "SELECT id FROM devices WHERE serial = 'DEMO-0001'")"
  d2="$(psql_value "SELECT id FROM devices WHERE serial = 'DEMO-0002'")"
  [[ -n "$tenant" && -n "$d1" && -n "$d2" ]] || fail "tenant / device ids not found in Postgres"

  provision_broker "$tenant"

  local own="tenants/$tenant/devices/$d1/shadow"
  local sibling="tenants/$tenant/devices/$d2/shadow"
  local foreign="tenants/$OTHER_TENANT/devices/$d1/shadow"
  local B=("$BACKEND_USER" "$BACKEND_PASSWORD" "e2e-backend")
  local D1=("$tenant" "$DEVICE_PASSWORD" "$d1")
  local D2=("$tenant" "$DEVICE_PASSWORD" "$d2")
  local X=("$OTHER_TENANT" "$DEVICE_PASSWORD" "$d1")

  if mqtt_client mosquitto_pub -h 127.0.0.1 -p 1883 -i anonymous -t "$own/reported" -m x -q 1 >/dev/null 2>&1; then
    fail "broker ACL: a client without credentials was allowed to connect and publish"
  fi
  log "  ok (refused): client without credentials"

  expect delivered "device publishes its own reported state"            "${B[@]}"  "${D1[@]}" "$own/reported"
  expect blocked   "device publishes another device's reported state"   "${B[@]}"  "${D1[@]}" "$sibling/reported"
  expect blocked   "device publishes under another tenant"              "${B[@]}"  "${D1[@]}" "$foreign/reported"
  expect blocked   "device publishes to a topic no resource declares"   "${B[@]}"  "${D1[@]}" "tenants/$tenant/devices/$d1/undeclared"
  expect delivered "device receives its own desired state"              "${D1[@]}" "${B[@]}"  "$own/desired"
  expect blocked   "device subscribes to another device's desired state" "${D2[@]}" "${B[@]}" "$own/desired"
  expect blocked   "another tenant's client with the same client id subscribes" "${X[@]}" "${B[@]}" "$own/desired"
  expect blocked   "device publishes its own desired state (the backend's direction)" "${B[@]}" "${D1[@]}" "$own/desired"
}

# --------------------------------------------------------------------
# gen-device: README "Device-side Quickstart"
# --------------------------------------------------------------------
stage_gen_device() {
  log "=== gen-device ==="

  rm -rf "$DEVICE_DIR"
  mkdir -p "$TMP"
  cd "$TMP"

  log "mix igniter.new my_device --with nerves.new --install soot_device@github:soot-iot/soot_device@$SOOT_DEVICE_REF --yes"
  mix igniter.new my_device \
      --with nerves.new \
      --install "soot_device@github:soot-iot/soot_device@$SOOT_DEVICE_REF" \
      --yes

  cd "$DEVICE_DIR"

  log "mix test (generated device project, host target)"
  mix test
}

# --------------------------------------------------------------------
# build-firmware
# --------------------------------------------------------------------
stage_build_firmware() {
  log "=== build-firmware ==="
  cd "$DEVICE_DIR"

  export MIX_TARGET=qemu_aarch64
  log "MIX_TARGET=qemu_aarch64 mix deps.get"
  mix deps.get
  log "MIX_TARGET=qemu_aarch64 mix firmware (a cold build downloads the Nerves system)"
  mix firmware
  unset MIX_TARGET
}

# --------------------------------------------------------------------
# teardown
# --------------------------------------------------------------------
stage_teardown() {
  log "=== teardown ==="

  stage_stop_backend
  docker compose "${COMPOSE_ARGS[@]}" down -v --remove-orphans 2>/dev/null || true

  if [[ -d "$TMP" && "${SOOT_E2E_KEEP_TMP:-0}" != "1" ]]; then
    log "removing $TMP"
    rm -rf "$TMP"
  fi
}

stage_all() {
  stage_setup
  stage_gen_backend
  stage_seed
  stage_backend_tests
  stage_start_backend
  stage_device_flow
  stage_broker_acl

  if [[ "${SKIP_FIRMWARE:-0}" == "1" ]]; then
    log "SKIP_FIRMWARE=1: skipping gen-device and build-firmware"
  else
    stage_gen_device
    stage_build_firmware
  fi

  stage_stop_backend
}

case "${1:-all}" in
  setup)          stage_setup ;;
  gen-backend)    stage_gen_backend ;;
  seed)           stage_seed ;;
  backend-tests)  stage_backend_tests ;;
  start-backend)  stage_start_backend ;;
  stop-backend)   stage_stop_backend ;;
  device-flow)    stage_device_flow ;;
  broker-acl)     stage_broker_acl ;;
  gen-device)     stage_gen_device ;;
  build-firmware) stage_build_firmware ;;
  teardown)       stage_teardown ;;
  all)            stage_all ;;
  *)
    cat <<USAGE >&2
unknown stage: $1

Stages: setup gen-backend seed backend-tests start-backend device-flow
        broker-acl gen-device build-firmware stop-backend teardown all
USAGE
    exit 2
    ;;
esac
