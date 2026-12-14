#!/usr/bin/env bash
# End-to-end integration test for the Soot framework.
#
# Body of `.github/workflows/integration.yml` and the local reproducer.
# It runs the commands of the README's Quickstart against real
# Postgres, ClickHouse and an MQTT broker (EMQX or Mosquitto) set up
# for client certificates, then drives the generated backend with the
# real device runtime over HTTPS and MQTT.
#
#   ./scripts/integration_e2e.sh [stage]
#
# Stages (`all` runs them in this order):
#
#   setup          docker compose up (postgres, clickhouse, broker)
#   gen-backend    mix igniter.new my_iot --with phx.new --install gettext@1.0.2,soot@...,
#                  then mix soot.install --yes again, which must change nothing
#   seed           ash.setup, ash_pki.init, soot.seed --demo,
#                  soot_telemetry.migrate (ClickHouse tables),
#                  soot_segments.migrate (the cpu rollup), a server
#                  certificate for the broker, soot.contracts.build,
#                  soot.broker.gen_config, ash_mqtt.gen.emqx_auth
#   backend-tests  mix soot.gen.phoenix_test + mix test in the generated app
#   start-backend  mix phx.server in the background; sign in as the seeded
#                  admin by magic link and load /admin
#   broker-setup   make the broker the generated backend's: mutual TLS
#                  with the fleet's CA, the generated ACL, (EMQX) the
#                  authenticator that asks the backend's /broker/auth;
#                  then wait for the backend's own MQTT connection
#   device-flow    scripts/e2e_device.exs: enroll, fetch the contract,
#                  upload Arrow batches and read them back from
#                  ClickHouse, connect to the broker with the enrolled
#                  certificate, shadow and command round trips, what a
#                  second device's certificate can and cannot do; then
#                  restart the backend and check what must survive it
#                  and that the admin UI shows the uploaded rows and
#                  the device's page
#   gen-device     mix igniter.new my_device --with nerves.new
#                  --install soot_device@..., then its host test suite
#   build-firmware a demo device's credentials and the backend's
#                  address go into the project the way docs/FIRST-DEVICE.md
#                  says, then MIX_TARGET=qemu_aarch64 mix firmware
#   qemu-flow      boot that firmware in QEMU (user-mode networking, the
#                  host is 10.0.2.2) against the running backend and
#                  broker: it enrolls, connects to the broker with its
#                  operational certificate, reports its shadow, applies a
#                  desired state, answers ping, uploads telemetry; after
#                  losing power it carries on as the same device; on EMQX
#                  a quarantined device is refused by the broker
#   stop-backend   stop the background backend
#   teardown       docker compose down -v, remove the working directory
#
# What is not covered: a physical board (see docs/INTEGRATION-SPEC.md).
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
#   SKIP_FIRMWARE         1 skips gen-device, build-firmware and qemu-flow in `all`
#   SKIP_QEMU             1 skips qemu-flow in `all` (no qemu-system-aarch64)
#   SOOT_E2E_KEEP_TMP     1 keeps the working directory on teardown
#   SOOT_E2E_*_PORT       host ports: POSTGRES (5432), CH_HTTP (8123),
#                         CH_TCP (9000), MQTT (1883, the backend's
#                         listener), MQTTS (8883, the devices'),
#                         EMQX_DASH (18083), BACKEND (4000), DEVICE (4443),
#                         QEMU_SSH (10022, the VM's SSH port on loopback)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TMP="${SOOT_E2E_TMP:-/tmp/soot_e2e}"
BACKEND_DIR="$TMP/my_iot"
DEVICE_DIR="$TMP/my_device"
BACKEND_PIDFILE="$TMP/backend.pid"
BACKEND_LOG="$TMP/backend.log"
QEMU_PIDFILE="$TMP/qemu.pid"
QEMU_LOG="$TMP/qemu.log"
# How a QEMU guest with user-mode networking reaches this machine's
# loopback interface. The device listener's and the broker's
# certificates name it next to localhost.
QEMU_HOST=10.0.2.2
# The demo device the firmware is built for (the device-flow stage
# enrolls DEMO-0001 and DEMO-0002 and borrows DEMO-0003's bootstrap
# certificate).
QEMU_SERIAL="${SOOT_E2E_QEMU_SERIAL:-DEMO-0005}"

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
export SOOT_E2E_MQTTS_PORT="${SOOT_E2E_MQTTS_PORT:-8883}"
export SOOT_E2E_EMQX_DASH_PORT="${SOOT_E2E_EMQX_DASH_PORT:-18083}"
export SOOT_E2E_CH_HTTP_PORT="${SOOT_E2E_CH_HTTP_PORT:-8123}"
export SOOT_E2E_CH_TCP_PORT="${SOOT_E2E_CH_TCP_PORT:-9000}"
export SOOT_E2E_BACKEND_PORT="${SOOT_E2E_BACKEND_PORT:-4000}"
export SOOT_E2E_DEVICE_PORT="${SOOT_E2E_DEVICE_PORT:-4443}"
export SOOT_E2E_QEMU_SSH_PORT="${SOOT_E2E_QEMU_SSH_PORT:-10022}"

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

# The broker address devices are told in the contract bundle
# (broker.json), read by `mix soot.contracts.build`; the broker's
# server certificate is issued for this name.
export SOOT_BROKER_HOST=localhost
export SOOT_BROKER_PORT="$SOOT_E2E_MQTTS_PORT"
# Where the certificates issued from here on say their CRL is.
export SOOT_CRL_BASE_URL="http://localhost:$SOOT_E2E_BACKEND_PORT/crl"

# EMQX REST API key, provisioned from scripts/emqx_api_keys.
EMQX_URL="http://localhost:$SOOT_E2E_EMQX_DASH_PORT"
EMQX_KEY=soot_e2e
EMQX_SECRET=soot_e2e_secret

# The backend's own broker user, and the secret EMQX presents to the
# backend's /broker/auth (at least 32 bytes).
BACKEND_USER=backend
BACKEND_PASSWORD=backend-secret
BROKER_AUTH_SECRET=soot-e2e-broker-auth-secret-0123456789abcdef
# How the broker's container reaches the backend on the host.
BROKER_AUTH_URL="http://host.docker.internal:$SOOT_E2E_BACKEND_PORT/broker/auth"

# The backend runs as a named node so that the device half of the test
# can call into it (send a command, change a desired state).
BACKEND_NODE="soot_e2e_backend_$SOOT_E2E_BACKEND_PORT"

# Explicit project name: the default (the compose files' directory name,
# `scripts`) is shared with any other checkout that keeps compose files
# in a `scripts/` directory.
COMPOSE_ARGS=(-p soot_e2e -f "$SCRIPT_DIR/docker-compose.base.yml" -f "$SCRIPT_DIR/docker-compose.$BROKER.yml")
BROKER_CONTAINER="soot_e2e_$BROKER"
# Where the broker's files live inside its container.
case "$BROKER" in
  emqx)      BROKER_ETC=/opt/emqx/etc/soot ;;
  mosquitto) BROKER_ETC=/mosquitto/config/soot ;;
esac

STREAMS=(MyIot.Telemetry.Cpu MyIot.Telemetry.Memory MyIot.Telemetry.Disk MyIot.Telemetry.OutdoorTemperature)
MQTT_RESOURCES=(MyIot.Devices.DeviceShadow MyIot.Devices.DeviceCommands)

log()  { printf '[soot-e2e %s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
fail() { log "FAIL: $*"; exit 1; }

mqtt_args()   { printf -- "$1 %s " "${MQTT_RESOURCES[@]}"; }

# Evaluate Elixir in the running backend and print the result.
backend_eval() {
  elixir --sname "soot_e2e_ctl_$$_$RANDOM" --rpc-eval "$BACKEND_NODE@$(hostname -s)" "IO.inspect($1)"
}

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

  for tool in mix elixir docker psql curl openssl; do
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
  check_port "$SOOT_E2E_MQTTS_PORT"    "mqtts"      "SOOT_E2E_MQTTS_PORT"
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

  if [[ "$BROKER" == emqx ]]; then
    # EMQX runs in a container and calls the backend's /broker/auth on
    # the host, which it reaches on the Docker bridge, not on loopback.
    log "config/dev.exs: endpoint on all interfaces, so the broker's container reaches /broker/auth"
    sed -i 's/http: \[ip: {127, 0, 0, 1}\]/http: [ip: {0, 0, 0, 0}]/' config/dev.exs
    grep -q 'http: \[ip: {0, 0, 0, 0}\]' config/dev.exs || fail "could not rebind the dev endpoint in config/dev.exs"
  fi

  log "mix compile --warnings-as-errors (generated project)"
  mix compile --warnings-as-errors

  # Everything the installers wrote, the migration included, is as
  # `mix format` leaves it.
  log "mix format --check-formatted (generated project)"
  mix format --check-formatted

  # The installer can be run again (after a library upgrade, say): on
  # the project it has just generated a second run changes nothing. The
  # project as it is now is committed first, so that the edits made
  # above do not count.
  log "mix soot.install --yes a second time: expecting no change"
  [[ -d .git ]] || git init -q
  git add -A
  git -c user.name=soot-e2e -c user.email=soot-e2e@localhost \
      commit -q --allow-empty -m "soot-e2e: before the second mix soot.install"
  mix soot.install --yes
  if [[ -n "$(git status --porcelain)" ]]; then
    git status --short >&2
    git --no-pager diff >&2
    fail "a second mix soot.install --yes changed the generated project"
  fi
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

  local migrations
  migrations="$(ls priv/repo/migrations/*.exs | xargs -n1 basename | sed 's/^[0-9]*_//' | sort | tr '\n' ' ')"
  [[ "$migrations" == "install_soot.exs install_soot_extensions_1.exs " ]] \
    || fail "expected the install to generate the migrations install_soot and install_soot_extensions_1, found: $migrations"

  log "mix ash_pki.init --out priv/pki"
  mix ash_pki.init --out priv/pki
  for file in priv/pki/server_chain.pem priv/pki/trust_bundle.pem; do
    [[ "$(grep -c -- '^-----BEGIN CERTIFICATE-----$' "$file")" == 2 ]] \
      || fail "$file does not hold two well-formed PEM certificates"
  done

  log "mix soot.seed --demo"
  mix soot.seed --demo

  # Keys, bootstrap credentials and enrollment tokens are on disk now;
  # none of it may be picked up by `git add`.
  [[ -f priv/pki/server_key.pem && -f priv/pki/devices/DEMO-0001/enrollment_token ]] \
    || fail "priv/pki lacks the server key or the demo devices' enrollment material"
  for secret in priv/pki/server_key.pem priv/pki/devices/DEMO-0001/enrollment_token; do
    git check-ignore -q "$secret" || fail "git does not ignore $secret"
  done
  [[ -z "$(git ls-files --others --exclude-standard -- priv/pki)" ]] \
    || fail "git would add files under priv/pki: $(git ls-files --others --exclude-standard -- priv/pki | head -3)"

  log "mix soot_telemetry.migrate"
  mix soot_telemetry.migrate
  [[ "$(clickhouse_client -q "SELECT count() FROM system.tables WHERE database = '$CH_DATABASE' AND name LIKE 'telemetry_%'")" == "${#STREAMS[@]}" ]] \
    || fail "mix soot_telemetry.migrate did not create the ${#STREAMS[@]} telemetry tables in ClickHouse database $CH_DATABASE"

  # The generated segment over the cpu stream: its table and view,
  # before any telemetry exists.
  log "mix soot_segments.migrate"
  mix soot_segments.migrate
  [[ "$(clickhouse_client -q "SELECT count() FROM system.tables WHERE database = '$CH_DATABASE' AND name IN ('segment_cpu_five_minute_v1', 'segment_cpu_five_minute_v1_mv')")" == 2 ]] \
    || fail "mix soot_segments.migrate did not create the cpu segment's table and view"
  mix soot_segments.migrate | grep -q "up to date" \
    || fail "a second mix soot_segments.migrate did not report the segment as up to date"

  # The device listener's certificate, as in docs/FIRST-DEVICE.md step
  # 4: for the address devices connect to. Here that is localhost for
  # the host-run device and $QEMU_HOST for the firmware in QEMU.
  log "mix ash_pki.gen.cert: server certificate for the device listener (localhost, $QEMU_HOST)"
  mix ash_pki.gen.cert --issuer intermediate --template server --name device_listener \
      --subject "/CN=localhost" --san dns:localhost --san "ip:$QEMU_HOST" --out priv/pki
  cat priv/pki/device_listener.cert.pem priv/pki/intermediate_ca.pem > priv/pki/device_listener_chain.pem
  git check-ignore -q priv/pki/device_listener.key.pem || fail "git does not ignore priv/pki/device_listener.key.pem"

  # Devices verify the broker's certificate against the name the
  # contract bundle gives them, so it is issued for exactly that name
  # (and for the address the QEMU firmware overrides it with).
  log "mix ash_pki.gen.cert: server certificate for the broker ($SOOT_BROKER_HOST, $QEMU_HOST)"
  mix ash_pki.gen.cert --issuer intermediate --template server --name broker \
      --subject "/CN=$SOOT_BROKER_HOST" --san "dns:$SOOT_BROKER_HOST" --san "ip:$QEMU_HOST" --out priv/broker/certs

  log "mix soot.contracts.build"
  # No --stream / --mqtt: the task bundles the configured streams and
  # the MQTT resources of the application's domains.
  mix soot.contracts.build --signing-ca intermediate
  for stream in cpu memory disk outdoor_temperature; do
    [[ -f "priv/contracts/current/streams/$stream.json" ]] \
      || fail "the contract bundle built without --stream lacks streams/$stream.json"
  done
  grep -q "\"port\": *$SOOT_BROKER_PORT" priv/contracts/current/broker.json \
    || fail "the contract bundle's broker.json does not name port $SOOT_BROKER_PORT: $(cat priv/contracts/current/broker.json 2>&1)"
  grep -q '"ping"' priv/contracts/current/commands.json \
    || fail "the contract bundle's commands.json does not hold the ping command"

  if [[ "$BROKER" == mosquitto ]]; then
    # The command of docs/FIRST-DEVICE.md step 5: no --resource (the
    # task takes the MQTT resources of the application's domains), and
    # the directory it writes is the one the broker gets.
    log "mix soot.broker.gen_config (a directory for Mosquitto)"
    mix soot.broker.gen_config --out priv/broker/mosquitto --mosquitto-only \
        --backend-user "$BACKEND_USER" --broker-dir "$BROKER_ETC" \
        --backend-listener 1883 --persistence-dir /mosquitto/data \
        --server-cert priv/pki/device_listener_chain.pem \
        --server-key priv/pki/device_listener.key.pem
    for file in mosquitto.conf mosquitto.acl ca.pem server.pem server.key; do
      [[ -s "priv/broker/mosquitto/$file" ]] || fail "mix soot.broker.gen_config wrote no priv/broker/mosquitto/$file"
    done
    grep -q 'shadow/reported' priv/broker/mosquitto/mosquitto.acl \
      || fail "the Mosquitto ACL rendered without --resource does not cover the shadow"
    git check-ignore -q priv/broker/mosquitto/server.key || fail "git does not ignore priv/broker/mosquitto/server.key"
  else
    log "mix soot.broker.gen_config"
    # shellcheck disable=SC2046
    mix soot.broker.gen_config --out priv/broker $(mqtt_args --resource) --backend-user "$BACKEND_USER" --emqx-only
  fi

  if [[ "$BROKER" == emqx ]]; then
    log "mix ash_mqtt.gen.emqx_auth (authenticator -> $BROKER_AUTH_URL)"
    mix ash_mqtt.gen.emqx_auth --auth-url "$BROKER_AUTH_URL" --secret "$BROKER_AUTH_SECRET" \
        --cacertfile "$BROKER_ETC/ca.pem" --certfile "$BROKER_ETC/server.pem" --keyfile "$BROKER_ETC/server.key"
    [[ -s priv/broker/emqx_auth.hocon ]] || fail "mix ash_mqtt.gen.emqx_auth wrote no priv/broker/emqx_auth.hocon"
  fi

  [[ "$(psql_value "SELECT count(*) FROM devices WHERE state = 'bootstrapped'")" == "5" ]] \
    || fail "expected 5 bootstrapped demo devices in Postgres"
  [[ -s priv/pki/devices/DEMO-0001/enrollment_token ]] \
    || fail "soot.seed --demo did not write enrollment material"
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

  # What the generated config/runtime.exs reads for MQTT: the backend's
  # own connection (MyIot.Mqtt), on the broker's password listener, and
  # the secret of /broker/auth. The share group is a long random value,
  # which is what a Mosquitto deployment needs.
  log "mix phx.server (node $BACKEND_NODE, http :$SOOT_E2E_BACKEND_PORT, device https :$SOOT_E2E_DEVICE_PORT)"
  PORT="$SOOT_E2E_BACKEND_PORT" \
  SOOT_TLS_CERT=priv/pki/device_listener_chain.pem \
  SOOT_TLS_KEY=priv/pki/device_listener.key.pem \
  SOOT_MQTT_URL="mqtt://localhost:$SOOT_E2E_MQTT_PORT" \
  SOOT_MQTT_USERNAME="$BACKEND_USER" \
  SOOT_MQTT_PASSWORD="$BACKEND_PASSWORD" \
  SOOT_MQTT_SHARE_GROUP="soot-e2e-$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')" \
  SOOT_BROKER_AUTH_SECRET="$BROKER_AUTH_SECRET" \
    nohup elixir --sname "$BACKEND_NODE" -S mix phx.server >>"$BACKEND_LOG" 2>&1 &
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

  # The broker's authentication endpoint only answers the broker.
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -d '{}' "$base/broker/auth")"
  [[ "$code" == 401 ]] || fail "POST /broker/auth without the secret answered $code, expected 401"
  code="$(curl -s -o "$TMP/broker_auth.json" -w '%{http_code}' -X POST -H 'content-type: application/json' \
    -H "authorization: Bearer $BROKER_AUTH_SECRET" \
    -d '{"clientid":"x","username":"backend","cert_common_name":"","cert_subject":"","peerhost":"127.0.0.1"}' "$base/broker/auth")"
  [[ "$code" == 200 ]] && grep -q '"ignore"' "$TMP/broker_auth.json" \
    || fail "POST /broker/auth for a client without a certificate answered $code $(cat "$TMP/broker_auth.json"), expected 200 ignore"

  # The CRL distribution point the certificates name.
  local ca_id
  ca_id="$(psql_value "SELECT id FROM certificate_authorities WHERE name = 'intermediate'")"
  curl -sf -o "$TMP/intermediate.crl" "$base/crl/$ca_id.crl" \
    || fail "GET /crl/$ca_id.crl did not serve the intermediate CA's revocation list"
  openssl crl -inform DER -in "$TMP/intermediate.crl" -noout -CAfile "$BACKEND_DIR/priv/pki/intermediate_ca.pem" 2>/dev/null \
    || fail "the revocation list at /crl/$ca_id.crl is not a CRL signed by the intermediate CA"

  log "backend surface ok: /sign-in 200, /admin 302, device listener refuses clients without a certificate, /broker/auth needs its secret, /crl serves a signed CRL"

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
# broker-setup: the broker of the generated backend
# --------------------------------------------------------------------
stage_broker_setup() {
  log "=== broker-setup ($BROKER) ==="
  cd "$BACKEND_DIR"

  local stage="$TMP/broker/soot" code

  case "$BROKER" in
    emqx)
      # What the broker needs on its disk: the CA certificates client
      # certificates are verified against, its own certificate (with the
      # intermediate, so clients can build the chain) and key.
      rm -rf "$stage"
      mkdir -p "$stage"
      cp priv/pki/trust_bundle.pem "$stage/ca.pem"
      # (`mix ash_pki.gen.cert` ends the file without a newline.)
      { cat priv/broker/certs/broker.cert.pem; echo; cat priv/pki/intermediate_ca.pem; } > "$stage/server.pem"
      cp priv/broker/certs/broker.key.pem "$stage/server.key"
      cp priv/broker/emqx_auth.hocon "$stage/"
      # The broker runs as an unprivileged user inside the container.
      chmod 0755 "$stage"
      chmod 0644 "$stage"/*
      docker cp "$stage/." "$BROKER_CONTAINER:$BROKER_ETC"

      code="$(curl -s -o /dev/null -w '%{http_code}' -u "$EMQX_KEY:$EMQX_SECRET" \
        -H 'content-type: application/json' \
        -d "{\"user_id\":\"$BACKEND_USER\",\"password\":\"$BACKEND_PASSWORD\"}" \
        "$EMQX_URL/api/v5/authentication/password_based%3Abuilt_in_database/users")"
      [[ "$code" == 201 || "$code" == 409 ]] || fail "could not create EMQX user $BACKEND_USER (HTTP $code)"

      log "emqx ctl conf load emqx_auth.hocon (mutual TLS listener, authentication chain)"
      docker exec "$BROKER_CONTAINER" emqx ctl conf load "$BROKER_ETC/emqx_auth.hocon"

      log "mix ash_mqtt.push.emqx_auth"
      mix ash_mqtt.push.emqx_auth --auth-url "$BROKER_AUTH_URL" --secret "$BROKER_AUTH_SECRET" \
          --url "$EMQX_URL" --api-key "$EMQX_KEY" --api-secret "$EMQX_SECRET"

      log "mix soot.broker.push_emqx"
      mix soot.broker.push_emqx --url "$EMQX_URL" --api-key "$EMQX_KEY" --api-secret "$EMQX_SECRET"

      curl -sf -u "$EMQX_KEY:$EMQX_SECRET" "$EMQX_URL/api/v5/authorization/sources/file" \
        | grep -q 'cert_common_name}/shadow/reported' \
        || fail "EMQX file authorization source does not hold the pushed, certificate-bound rules"

      # The chain in the order that matters: the backend decides for
      # clients with a certificate, the built-in database for the rest.
      [[ "$(curl -sf -u "$EMQX_KEY:$EMQX_SECRET" "$EMQX_URL/api/v5/authentication" | grep -o '"backend":"[a-z_]*"' | tr '\n' ' ')" \
          == '"backend":"http" "backend":"built_in_database" ' ]] \
        || fail "EMQX authentication chain is not [http, built_in_database]"

      curl -sf -u "$EMQX_KEY:$EMQX_SECRET" "$EMQX_URL/api/v5/listeners/ssl:default" \
        | grep -q '"fail_if_no_peer_cert":true' \
        || fail "EMQX ssl:default listener does not require a client certificate"
      ;;
    mosquitto)
      # docs/FIRST-DEVICE.md step 5: the generated directory goes into
      # the container, the backend's user into the password file
      # mosquitto.conf names.
      docker cp priv/broker/mosquitto/. "$BROKER_CONTAINER:$BROKER_ETC"
      docker exec "$BROKER_CONTAINER" mosquitto_passwd -b -c "$BROKER_ETC/mosquitto.passwd" \
          "$BACKEND_USER" "$BACKEND_PASSWORD" \
        || fail "could not create the Mosquitto password file"

      log "restarting Mosquitto with the generated mosquitto.conf"
      docker restart "$BROKER_CONTAINER" >/dev/null
      for _ in $(seq 1 30); do
        (echo > "/dev/tcp/127.0.0.1/$SOOT_E2E_MQTTS_PORT") 2>/dev/null && break
        sleep 1
      done
      (echo > "/dev/tcp/127.0.0.1/$SOOT_E2E_MQTTS_PORT") 2>/dev/null \
        || { docker logs --tail 30 "$BROKER_CONTAINER" >&2; fail "Mosquitto did not come up with the generated configuration"; }
      ;;
  esac

  await_backend_mqtt
}

# The backend started before the broker would let it in; MyIot.Mqtt
# keeps trying.
await_backend_mqtt() {
  for _ in $(seq 1 60); do
    if [[ "$(backend_eval 'MyIot.Mqtt.connected?()' 2>/dev/null)" == true ]]; then
      log "the backend is connected to the broker as '$BACKEND_USER'"
      return 0
    fi
    sleep 1
  done
  tail -30 "$BACKEND_LOG" >&2 || true
  fail "the backend did not connect to the broker within 60s"
}

# --------------------------------------------------------------------
# device-flow: the device runtime against backend and broker
# --------------------------------------------------------------------
run_device() {
  SOOT_E2E_PHASE="$1" \
  SOOT_E2E_BROKER="$BROKER" \
  SOOT_E2E_BACKEND_NODE="$BACKEND_NODE" \
  SOOT_E2E_DEVICE_URL="https://localhost:$SOOT_E2E_DEVICE_PORT" \
  SOOT_E2E_PKI_DIR="$BACKEND_DIR/priv/pki" \
  SOOT_E2E_CH_URL="http://$CH_USER:$CH_PASSWORD@localhost:$SOOT_E2E_CH_HTTP_PORT" \
  SOOT_E2E_CH_DATABASE="$CH_DATABASE" \
  SOOT_E2E_DEVICE_STORAGE="$TMP/device_storage" \
  SOOT_E2E_MQTT_PORT="$SOOT_E2E_MQTT_PORT" \
  SOOT_E2E_MQTTS_PORT="$SOOT_E2E_MQTTS_PORT" \
  SOOT_E2E_BACKEND_USER="$BACKEND_USER" \
  SOOT_E2E_BACKEND_PASSWORD="$BACKEND_PASSWORD" \
    elixir --sname "soot_e2e_device_$SOOT_E2E_BACKEND_PORT" "$SCRIPT_DIR/e2e_device.exs"
}

stage_device_flow() {
  log "=== device-flow ==="
  local serial=DEMO-0001 state with_cert reported sessions

  run_device main

  state="$(psql_value "SELECT state FROM devices WHERE serial = '$serial'")"
  [[ "$state" == operational ]] || fail "device $serial is '$state' in Postgres, expected operational"

  with_cert="$(psql_value "SELECT count(*) FROM devices WHERE serial = '$serial' AND operational_certificate_id IS NOT NULL")"
  [[ "$with_cert" == 1 ]] || fail "device $serial has no operational certificate on file"

  reported="$(psql_value "SELECT s.reported->>'firmware_version' FROM device_shadows s JOIN devices d ON d.id = s.device_id WHERE d.serial = '$serial'")"
  [[ "$reported" == e2e-1.0.0 ]] \
    || fail "device_shadows.reported of $serial in Postgres holds firmware_version '$reported', expected what the device reported over MQTT"

  sessions="$(psql_value "SELECT count(*) FROM telemetry_ingest_sessions")"
  [[ "$sessions" -ge 2 ]] || fail "expected ingest sessions for two streams in Postgres, found $sessions"

  log "Postgres: $serial is operational, its shadow row holds the reported state, ingest sessions are on file"

  # The segment's view rolled up every cpu row the device uploaded.
  local cpu_rows cpu_rolled_up
  cpu_rows="$(clickhouse_client -q "SELECT count() FROM telemetry_cpu")"
  cpu_rolled_up="$(clickhouse_client -q "SELECT countMerge(samples_state) FROM segment_cpu_five_minute_v1")"
  [[ "$cpu_rows" -gt 0 && "$cpu_rows" == "$cpu_rolled_up" ]] \
    || fail "telemetry_cpu holds $cpu_rows rows, the cpu segment rolled up $cpu_rolled_up"
  log "ClickHouse: the cpu segment holds all $cpu_rows rows of telemetry_cpu"

  # What has to survive a restart of the backend: the sequence
  # high-water marks (a device that starts numbering again must be told
  # so, not have its rows written twice), the shadow state, and the
  # MQTT connection coming back by itself.
  log "restarting the backend"
  stage_stop_backend
  stage_start_backend
  await_backend_mqtt

  run_device after-restart

  check_admin_shows_device "http://localhost:$SOOT_E2E_BACKEND_PORT" "$serial"
}

# What the operator sees once a device has uploaded: the telemetry page
# lists the stream's rows read from ClickHouse with the device's serial
# and charts its values, the device's own page shows it operational
# with its uploads, its shadow and its controls, and the segment page
# charts the rollup. Uses the session `check_magic_link_sign_in` left
# behind when the backend was (re)started.
check_admin_shows_device() {
  local base="$1" serial="$2" jar="$TMP/signin.cookies" page="$TMP/admin.html" code id rows flat

  code="$(curl -s -b "$jar" -o "$page" -w '%{http_code}' "$base/admin/telemetry?stream=outdoor_temperature")"
  [[ "$code" == 200 ]] || fail "GET /admin/telemetry?stream=outdoor_temperature as the signed-in admin answered $code"
  grep -q 'id="soot-telemetry-stream-outdoor_temperature-rows"' "$page" \
    || fail "/admin/telemetry shows no rows for the outdoor_temperature stream the device uploaded to"
  grep -q "$serial" "$page" || fail "/admin/telemetry does not name $serial next to its rows"
  if grep -q 'role="alert"' "$page"; then
    fail "/admin/telemetry reports an error reading a stream from ClickHouse"
  fi

  flat="$(tr -d '\n' < "$page")"
  rows="$(grep -o 'id="soot-telemetry-stream-outdoor_temperature-count"[^>]*>[^<]*' <<< "$flat" | grep -o '[0-9]\+' | tail -1)"
  [[ "${rows:-0}" -ge 1 ]] || fail "/admin/telemetry counts '${rows:-}' rows in outdoor_temperature, expected at least 1"

  grep -q 'id="soot-telemetry-stream-outdoor_temperature-chart-celsius"' "$page" \
    || fail "/admin/telemetry has no chart of outdoor_temperature.celsius"
  grep -q 'id="soot-telemetry-tab-cpu"' "$page" \
    || fail "/admin/telemetry does not offer the cpu stream as a tab"

  # The cpu rows were built from Mobius windows a moment ago (the
  # test's outdoor_temperature rows carry no time of their own), so the
  # chart of the last hour has something drawn: a line, or dots for
  # lone samples.
  code="$(curl -s -b "$jar" -o "$page" -w '%{http_code}' "$base/admin/telemetry?stream=cpu")"
  [[ "$code" == 200 ]] || fail "GET /admin/telemetry?stream=cpu answered $code"
  tr -d '\n' < "$page" | grep -o '<figure[^>]*id="soot-telemetry-stream-cpu-chart-load_1m".*</figure>' \
    | grep -q 'class="soot-chart-\(line\|dots\)"' \
    || fail "/admin/telemetry draws nothing in the chart of cpu.load_1m"

  id="$(psql_value "SELECT id FROM devices WHERE serial = '$serial'")"
  code="$(curl -s -b "$jar" -o "$page" -w '%{http_code}' "$base/admin/devices/$id")"
  [[ "$code" == 200 ]] || fail "GET /admin/devices/$id answered $code"
  flat="$(tr -d '\n' < "$page")"
  grep -q 'id="soot-device-state"[^>]*>[[:space:]]*operational' <<< "$flat" \
    || fail "the device page of $serial does not show it operational"
  grep -q 'id="soot-device-certificate-operational"' "$page" \
    || fail "the device page of $serial does not list its operational certificate"
  grep -q 'id="soot-device-sessions"' "$page" \
    || fail "the device page of $serial lists no ingest sessions"
  grep -q 'id="soot-action-device-quarantine-' "$page" \
    || fail "the device page of $serial has no Quarantine control"
  grep -q 'id="soot-device-telemetry-stream-cpu-chart-load_1m"' "$page" \
    || fail "the device page of $serial has no chart of cpu.load_1m"

  # The shadow panel: the backend is connected to the broker, the
  # attributes come from the generated DeviceShadow resource, the
  # device's report is shown, and the declared command has a button.
  grep -q 'id="soot-shadow-mqtt"[^>]*>MQTT connected' <<< "$flat" \
    || fail "the device page of $serial does not show the backend as connected to the broker"
  grep -o '<tr[^>]*id="soot-shadow-attribute-firmware_version".*</tr>' <<< "$flat" | grep -q 'e2e-1\.0\.' \
    || fail "the shadow panel of $serial does not show the firmware_version the device reported"
  grep -q 'id="soot-shadow-set-identify"' "$page" \
    || fail "the shadow panel of $serial has no control to set the desired identify"
  grep -q 'id="soot-shadow-command-ping"' "$page" \
    || fail "the shadow panel of $serial has no button for the ping command"

  # The generated segment: its page charts the rollup of the cpu rows.
  code="$(curl -s -b "$jar" -o "$page" -w '%{http_code}' "$base/admin/segments/cpu_five_minute")"
  [[ "$code" == 200 ]] || fail "GET /admin/segments/cpu_five_minute answered $code"
  if grep -q 'role="alert"' "$page"; then
    fail "/admin/segments/cpu_five_minute reports an error reading the segment from ClickHouse"
  fi
  tr -d '\n' < "$page" | grep -o '<figure[^>]*id="soot-segment-chart-samples".*</figure>' \
    | grep -q 'class="soot-chart-\(line\|dots\)"' \
    || fail "/admin/segments/cpu_five_minute draws nothing in the chart of the samples metric"

  log "admin UI: /admin/telemetry shows $rows outdoor_temperature rows of $serial from ClickHouse and charts them; its device page shows it operational with certificate, sessions, charts, shadow and controls; the cpu segment is charted"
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
# build-firmware: docs/FIRST-DEVICE.md steps 7 and 8, then the firmware
# --------------------------------------------------------------------
stage_build_firmware() {
  log "=== build-firmware ==="
  cd "$DEVICE_DIR"

  local pki="$BACKEND_DIR/priv/pki" creds="$BACKEND_DIR/priv/pki/devices/$QEMU_SERIAL"
  [[ -s "$creds/enrollment_token" ]] || fail "no enrollment material for $QEMU_SERIAL in $creds (run the seed stage first)"

  # Step 7: the device's bootstrap credentials and the backend's CA
  # certificates go into the firmware.
  log "mix soot_device.install: bootstrap credentials of $QEMU_SERIAL and the backend's CA certificates"
  rm -rf rootfs_overlay/etc/soot
  cat "$pki/root_ca.pem" "$pki/intermediate_ca.pem" > trust.pem
  mix soot_device.install --yes \
      --bootstrap-cert "$creds/bootstrap.cert.pem" \
      --bootstrap-key "$creds/bootstrap.key.pem" \
      --trust-pem trust.pem
  for file in bootstrap.pem bootstrap.key trust.pem; do
    [[ -s "rootfs_overlay/etc/soot/$file" ]] || fail "mix soot_device.install did not write rootfs_overlay/etc/soot/$file"
  done

  # Step 8: where the backend is, as the VM sees it. The contract
  # bundle names the broker as localhost (right for the host-run
  # device); for the VM the address is overridden.
  export MY_DEVICE_SERIAL="$QEMU_SERIAL"
  export MY_DEVICE_ENROLL_URL="https://$QEMU_HOST:$SOOT_E2E_DEVICE_PORT/enroll"
  export MY_DEVICE_CONTRACT_URL="https://$QEMU_HOST:$SOOT_E2E_DEVICE_PORT/.well-known/soot/contract"
  export MY_DEVICE_MQTT_HOST="$QEMU_HOST"
  SOOT_ENROLLMENT_TOKEN="$(cat "$creds/enrollment_token")"
  export SOOT_ENROLLMENT_TOKEN

  export MIX_TARGET=qemu_aarch64
  log "MIX_TARGET=qemu_aarch64 mix deps.get"
  mix deps.get
  log "MIX_TARGET=qemu_aarch64 mix firmware (a cold build downloads the Nerves system)"
  mix firmware

  # MQTT is part of every device: the client is in the firmware, and
  # the QUIC NIF its package lists is not.
  ls _build/qemu_aarch64_dev/rel/my_device/lib | grep -q '^emqtt-' \
    || fail "the firmware's release does not contain emqtt"
  if ls _build/qemu_aarch64_dev/rel/my_device/lib | grep -q '^quicer-'; then
    fail "the firmware's release contains the quicer NIF"
  fi
  unset MIX_TARGET
}

# --------------------------------------------------------------------
# qemu-flow: the firmware, booted, against backend and broker
# --------------------------------------------------------------------

# Evaluate Elixir on the device over SSH (the firmware carries the
# public keys in ~/.ssh) and print the result.
device_eval() {
  ssh -p "$SOOT_E2E_QEMU_SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=5 localhost "$1" 2>/dev/null
}

# wait_until <seconds> <command...>: poll once a second.
wait_until() {
  local seconds="$1"
  shift
  for _ in $(seq 1 "$seconds"); do
    if "$@"; then return 0; fi
    sleep 1
  done
  return 1
}

device_says()        { [[ "$(device_eval "$1" | tail -1)" == "$2" ]]; }
device_connected()   { device_says 'MyDevice.Device.mqtt_connected?()' true; }
device_up()          { device_says ':up' ':up'; }
device_shadow_identifies() { device_eval 'MyDevice.Device.shadow()' | grep -q '"identify" => true'; }
psql_is()            { [[ "$(psql_value "$1")" == "$2" ]]; }
clickhouse_at_least() { [[ "$(clickhouse_client -q "$1" 2>/dev/null || echo 0)" -ge "$2" ]]; }

# Report a row on the immediate stream from the device. Tried again for
# a minute: on a slow runner the pipeline can be busy with its first
# upload for longer than the call waits, right after boot.
device_reports_weather() {
  local answer=""
  for _ in $(seq 1 12); do
    answer="$(device_eval "MyDevice.Device.report_weather($1, $2)" | tail -1)"
    [[ "$answer" == "{:ok, "* ]] && return 0
    sleep 5
  done
  log "MyDevice.Device.report_weather($1, $2) answered: ${answer:-nothing}"
  return 1
}

qemu_log_tail() {
  log "device log:"
  device_eval 'for %{message: m, level: l} <- RingLogger.get(), s = IO.chardata_to_string(m), s =~ ~r/soot|mqtt|enroll|contract/i, do: IO.puts("#{l} #{String.slice(s, 0, 300)}")' >&2 || true
  log "QEMU console:"
  tail -40 "$QEMU_LOG" >&2 || true
}

qemu_fail() { qemu_log_tail; stop_qemu; fail "$@"; }

stop_qemu() {
  local pid
  if [[ -f "$QEMU_PIDFILE" ]]; then
    pid="$(cat "$QEMU_PIDFILE")"
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.5
    done
    kill -9 "$pid" 2>/dev/null || true
    rm -f "$QEMU_PIDFILE"
  fi
}

# Boot the disk image the way `mix nerves.gen.qemu` prints it.
boot_qemu() {
  local command="$1"
  if (echo > "/dev/tcp/127.0.0.1/$SOOT_E2E_QEMU_SSH_PORT") 2>/dev/null; then
    fail "port $SOOT_E2E_QEMU_SSH_PORT (the VM's SSH) already in use; export SOOT_E2E_QEMU_SSH_PORT=<free port> and re-run"
  fi

  # The subshell becomes QEMU (exec all the way down), so the recorded
  # pid is QEMU's.
  ( cd "$DEVICE_DIR" && exec nohup bash -c "exec $command" < /dev/null >> "$QEMU_LOG" 2>&1 ) &
  echo $! > "$QEMU_PIDFILE"
  wait_until 180 device_up || qemu_fail "the firmware did not answer on SSH port $SOOT_E2E_QEMU_SSH_PORT within 180s"
}

# Run in the backend as the seeded administrator, with `device` bound
# to the QEMU device's record.
backend_as_admin() {
  backend_eval "(fn ->
    require Ash.Query
    admin = MyIot.Accounts.User |> Ash.Query.filter(email == \"admin@example.com\") |> Ash.read_one!(authorize?: false)
    device = SootCore.device() |> Ash.Query.filter(serial == \"$QEMU_SERIAL\") |> Ash.read_one!(authorize?: false)
    _ = admin
    $1
  end).()"
}

# The declared command, sent the way the admin UI sends it. A try that
# gets no answer takes the command's five seconds.
device_pongs() {
  [[ "$(backend_as_admin 'MyIot.Mqtt.send_command(MyIot.Devices.DeviceCommands, :ping, device)' | tail -1)" == '{:ok, "pong"}' ]]
}

stage_qemu_flow() {
  log "=== qemu-flow ($QEMU_SERIAL, backend and broker at $QEMU_HOST) ==="
  command -v qemu-system-aarch64 >/dev/null || fail "missing tool: qemu-system-aarch64"
  cd "$DEVICE_DIR"

  local command device_id reported
  stop_qemu
  : > "$QEMU_LOG"

  # What docs/FIRST-DEVICE.md says to do without a board: write the
  # firmware to a disk image and take the QEMU command line from the
  # task.
  log "MIX_TARGET=qemu_aarch64 mix nerves.gen.qemu"
  MIX_TARGET=qemu_aarch64 mix nerves.gen.qemu > "$TMP/gen_qemu.log" 2>&1 \
    || { cat "$TMP/gen_qemu.log" >&2; fail "mix nerves.gen.qemu failed"; }
  command="$(sed -n '/^Command:$/,$p' "$TMP/gen_qemu.log" | tail -n +2 | tr -s ' \n' ' ')"
  [[ "$command" == qemu-system-aarch64* ]] \
    || { cat "$TMP/gen_qemu.log" >&2; fail "mix nerves.gen.qemu printed no qemu-system-aarch64 command"; }
  command="${command/127.0.0.1:10022-:22/127.0.0.1:$SOOT_E2E_QEMU_SSH_PORT-:22}"

  psql_is "SELECT state FROM devices WHERE serial = '$QEMU_SERIAL'" bootstrapped \
    || fail "$QEMU_SERIAL is not waiting for its enrollment: its token has been used"

  log "booting the firmware in QEMU"
  boot_qemu "$command"

  # Enrolled, with the certificate the backend issued.
  wait_until 120 psql_is "SELECT state FROM devices WHERE serial = '$QEMU_SERIAL'" operational \
    || qemu_fail "$QEMU_SERIAL did not become operational within 120s of booting"
  wait_until 30 device_says 'SootDeviceProtocol.Enrollment.enrolled?(MyDevice.Device.Runtime.Enrollment)' true \
    || qemu_fail "the backend has $QEMU_SERIAL as operational but the device does not hold an identity"
  device_id="$(psql_value "SELECT id FROM devices WHERE serial = '$QEMU_SERIAL'")"
  log "the firmware enrolled as $QEMU_SERIAL ($device_id)"

  # Connected to the broker as itself, and its shadow report arrived.
  wait_until 120 device_connected \
    || qemu_fail "the device did not connect to the broker within 120s"
  wait_until 60 psql_is "SELECT s.reported->>'firmware_version' FROM device_shadows s WHERE s.device_id = '$device_id'" 0.1.0 \
    || qemu_fail "the backend's shadow of $QEMU_SERIAL does not hold the firmware_version the device reports"
  reported="$(psql_value "SELECT s.reported->>'uptime_s' FROM device_shadows s WHERE s.device_id = '$device_id'")"
  [[ "$reported" =~ ^[0-9]+$ ]] || qemu_fail "the backend's shadow of $QEMU_SERIAL holds no uptime_s (got '$reported')"
  log "connected to the broker over mTLS; the backend holds its reported shadow (firmware_version 0.1.0, uptime_s $reported)"

  # A desired state set on the backend reaches the device, the handler
  # accepts it, and it comes back as reported.
  backend_as_admin 'SootCore.Shadows.put_desired(device.id, %{"identify" => true}, actor: admin) |> elem(0)' | grep -q '^:ok$' \
    || qemu_fail "SootCore.Shadows.put_desired for $QEMU_SERIAL failed"
  wait_until 60 psql_is "SELECT s.reported->>'identify' FROM device_shadows s WHERE s.device_id = '$device_id'" true \
    || qemu_fail "the device did not report the desired identify=true back"
  wait_until 30 device_shadow_identifies \
    || qemu_fail "MyDevice.Device.shadow() on the device does not hold identify => true"
  log "desired identify=true was applied by the device and reported back"

  # The declared command, answered by the generated handler.
  wait_until 6 device_pongs \
    || qemu_fail "the device did not answer ping with pong"
  log "ping answered: pong"

  # Telemetry: a row on the immediate stream arrives at once.
  device_reports_weather 21.5 40.0 \
    || qemu_fail "MyDevice.Device.report_weather/2 failed on the device"
  wait_until 60 clickhouse_at_least "SELECT count() FROM telemetry_outdoor_temperature WHERE device_id = '$device_id' AND celsius = 21.5" 1 \
    || qemu_fail "the row reported on the immediate stream did not arrive in ClickHouse"
  log "ClickHouse holds the device's immediate row"

  # The power goes, well within a minute of enrolling (QEMU is killed,
  # the guest gets no chance to flush anything). It comes back as the
  # same device: no second enrollment, which its used-up token would
  # not allow anyway; with its contract; on the broker; uploading.
  log "cutting the VM's power and starting it again"
  stop_qemu
  boot_qemu "$command"
  wait_until 30 device_says 'SootDeviceProtocol.Enrollment.enrolled?(MyDevice.Device.Runtime.Enrollment)' true \
    || qemu_fail "after losing power the device has no identity (and its enrollment token is used up)"
  wait_until 120 device_connected \
    || qemu_fail "after a restart the device did not connect to the broker within 120s"
  wait_until 30 device_shadow_identifies \
    || qemu_fail "after a restart the device's shadow no longer holds identify => true"
  device_reports_weather 22.5 41.0 \
    || qemu_fail "MyDevice.Device.report_weather/2 failed after the restart"
  wait_until 60 clickhouse_at_least "SELECT count() FROM telemetry_outdoor_temperature WHERE device_id = '$device_id' AND celsius = 22.5" 1 \
    || qemu_fail "after a restart the device's immediate row did not arrive in ClickHouse (it must keep its contract across a restart)"
  wait_until 6 device_pongs \
    || qemu_fail "after a restart the device did not answer ping"
  log "after losing power: the same device, connected, uploading, answering ping"

  # The batch streams (sampled into Mobius, uploaded every five
  # minutes) with their first upload.
  wait_until 420 clickhouse_at_least "SELECT count() FROM telemetry_cpu WHERE device_id = '$device_id'" 1 \
    || qemu_fail "no cpu batch of $QEMU_SERIAL arrived in ClickHouse within seven minutes"
  log "ClickHouse holds $(clickhouse_client -q "SELECT count() FROM telemetry_cpu WHERE device_id = '$device_id'") cpu row(s) of the device"

  # A quarantined device. EMQX asks the backend when a client connects,
  # so it is refused; Mosquitto cannot ask (see the README) and is not
  # tested for it. EMQX keeps the backend's answer for a minute
  # (authentication_settings.node_cache, on by default), so the test
  # waits that minute out before each reconnect.
  if [[ "$BROKER" == emqx ]]; then
    backend_as_admin 'SootCore.device().quarantine(device, actor: admin) |> elem(0)' | grep -q '^:ok$' \
      || qemu_fail "could not quarantine $QEMU_SERIAL"
    log "$QEMU_SERIAL quarantined; waiting out EMQX's authentication cache (65s)"
    sleep 65
    device_eval 'SootDeviceProtocol.MQTT.Client.reconnect(MyDevice.Device.Runtime.MQTT)' >/dev/null || true
    sleep 5
    if device_connected; then
      qemu_fail "a quarantined device is connected to EMQX after reconnecting"
    fi
    backend_as_admin 'SootCore.device().unquarantine(device, actor: admin) |> elem(0)' | grep -q '^:ok$' \
      || qemu_fail "could not release $QEMU_SERIAL from quarantine"
    sleep 65
    device_eval 'SootDeviceProtocol.MQTT.Client.reconnect(MyDevice.Device.Runtime.MQTT)' >/dev/null || true
    wait_until 120 device_connected \
      || qemu_fail "the device did not get back onto the broker after being released from quarantine"
    log "EMQX refused the device while it was quarantined and admitted it again afterwards"
  fi

  stop_qemu
}

# --------------------------------------------------------------------
# teardown
# --------------------------------------------------------------------
stage_teardown() {
  log "=== teardown ==="

  stage_stop_backend
  stop_qemu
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
  stage_broker_setup
  stage_device_flow

  if [[ "${SKIP_FIRMWARE:-0}" == "1" ]]; then
    log "SKIP_FIRMWARE=1: skipping gen-device and build-firmware"
  else
    stage_gen_device
    stage_build_firmware

    if [[ "${SKIP_QEMU:-0}" == "1" ]]; then
      log "SKIP_QEMU=1: skipping qemu-flow"
    else
      stage_qemu_flow
    fi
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
  broker-setup)   stage_broker_setup ;;
  device-flow)    stage_device_flow ;;
  gen-device)     stage_gen_device ;;
  build-firmware) stage_build_firmware ;;
  qemu-flow)      stage_qemu_flow ;;
  teardown)       stage_teardown ;;
  all)            stage_all ;;
  *)
    cat <<USAGE >&2
unknown stage: $1

Stages: setup gen-backend seed backend-tests start-backend broker-setup
        device-flow gen-device build-firmware qemu-flow stop-backend
        teardown all
USAGE
    exit 2
    ;;
esac
