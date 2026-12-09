# Trying Soot on a Raspberry Pi 3 A+

A backend on your own machine and one Raspberry Pi 3 A+ that enrolls
with it over WiFi and uploads telemetry. About an hour, most of it
waiting for builds.

**How far this has been tested.** Every command below was run on Linux
with Elixir 1.20 / OTP 29, with a server certificate issued for an IP
address. Firmware built this way has run on a physical 3A+: it joined
the WiFi, set its clock, enrolled, fetched the contract and uploaded
CPU and memory batches every five minutes, with the backend on another
subnet of the same network.

MQTT (device shadow and commands) is left out here. It needs a broker
and a NIF in the firmware that has not been cross-compiled for a Pi
yet. The device runs without it and logs that shadow and commands are
off.

## What you need

* Elixir 1.18 or later, Docker, `git`, `openssl`.
* For the firmware: `fwup`, `squashfs-tools`, and an SSH public key
  in `~/.ssh` (the Nerves project refuses to build without one). See
  the [Nerves installation guide](https://nerves.hexdocs.pm/installation.html).
* A Raspberry Pi 3 A+, a microSD card, and a 2.4 or 5 GHz WiFi
  network that both the Pi and your machine are on.
* Your machine's IP address on that network. The Pi checks that the
  server's certificate was issued for the address it connects to, so
  pick the address now and use it everywhere. If it changes later,
  repeat step 4 and rebuild the firmware.

```sh
export SERVER_IP=192.168.1.50      # your machine's LAN address
```

Open TCP port 4443 on your machine's firewall for the LAN. Nothing
else has to be reachable from the Pi.

All commands in one part of this guide are meant for the same
terminal, so the `export`s stay in effect.

## Part 1: the backend

### 1. Postgres and ClickHouse

The compose file in this repository starts both. The ports below are
deliberately not the defaults, so they cannot collide with a Postgres
or ClickHouse you already run.

```sh
git clone https://github.com/soot-iot/soot.git
export SOOT_E2E_POSTGRES_PORT=56432 SOOT_E2E_CH_HTTP_PORT=58123 SOOT_E2E_CH_TCP_PORT=59000
docker compose -p soot -f soot/scripts/docker-compose.base.yml up -d --wait
```

This Postgres keeps its data in memory: stopping the container
discards it, and you start again from step 3. Fine for a trial.

Tell the backend where ClickHouse is (keep these exported whenever you
run a `mix` command in `my_iot`):

```sh
export SOOT_CH_URL=http://localhost:58123
export SOOT_CH_USER=soot SOOT_CH_PASSWORD=soot SOOT_CH_DATABASE=telemetry
```

### 2. Generate the backend

```sh
mix archive.install hex igniter_new
mix archive.install hex phx_new

mix igniter.new my_iot --with phx.new \
    --install gettext@1.0.2,soot@github:soot-iot/soot --yes
cd my_iot
```

Point it at the Postgres port from step 1:

```sh
perl -pi -e 's/hostname: "localhost",/hostname: "localhost",\n  port: 56432,/' config/dev.exs config/test.exs
grep -n "port: 56432" config/dev.exs      # must print one line
```

### 3. Database, certificate authority, demo devices

```sh
mix ash.setup                      # database and tables
mix ash_pki.init --out priv/pki    # root CA, intermediate CA
mix soot.seed --demo               # tenant, admin user, five devices
```

Run them one at a time. `mix ash_pki.init` must end with `==> Done.`;
if it stops earlier, fix what it reports and run it again (it reuses
what it already created). `mix soot.seed --demo` needs the
`intermediate` CA that `mix ash_pki.init` creates, and when it cannot
find it, it prints which CAs it did find and where it looked.

`mix soot.seed --demo` writes what each demo device needs to enroll
into `priv/pki/devices/DEMO-0001/` (through `DEMO-0005`): a bootstrap
certificate, its key, and a single-use enrollment token.

### 4. A server certificate for your IP address

`mix ash_pki.init` made a server certificate for `localhost`, which
the Pi would reject. Issue one for `SERVER_IP`:

```sh
mix ash_pki.gen.cert --issuer intermediate --template server \
    --subject "/CN=$SERVER_IP" --san ip:$SERVER_IP \
    --name device_listener --out priv/pki
cat priv/pki/device_listener.cert.pem priv/pki/intermediate_ca.pem \
    > priv/pki/device_listener_chain.pem
```

Check it: this must print your address.

```sh
openssl x509 -in priv/pki/device_listener.cert.pem -noout -ext subjectAltName
```

(With a host name instead of an address, use `--san dns:<name>` and
that name in every URL below.)

### 5. Telemetry tables and the contract

```sh
mix soot_telemetry.migrate         # ClickHouse tables

mix soot.contracts.build --signing-ca intermediate \
    --mqtt MyIot.Devices.DeviceShadow --mqtt MyIot.Devices.DeviceCommands \
    --stream MyIot.Telemetry.Cpu --stream MyIot.Telemetry.Memory \
    --stream MyIot.Telemetry.Disk --stream MyIot.Telemetry.OutdoorTemperature
```

The contract is what a device fetches after enrolling: which
telemetry streams exist and what their columns are.

### 6. Start it

```sh
SOOT_TLS_CERT=priv/pki/device_listener_chain.pem \
SOOT_TLS_KEY=priv/pki/device_listener.key.pem \
mix phx.server
```

Two listeners are now up:

* `http://localhost:4000` for you, with the admin UI at `/admin`.
  There are no passwords; you sign in with a link sent by email, and
  in development the email goes to a mailbox page instead of a mail
  server:

  1. open `http://localhost:4000/sign-in`, enter `admin@example.com`
     (the user `mix soot.seed --demo` created) and press the button;
  2. open `http://localhost:4000/dev/mailbox`, open the "Your login
     link" message and follow its link;
  3. press "Sign in" on the page it leads to, then go to
     `http://localhost:4000/admin`.

  Only `admin@example.com` gets a link; for any other address the form
  answers the same way and sends nothing.
* `https://<SERVER_IP>:4443` for devices. It requires a client
  certificate.

Open a second terminal and check the device listener the way the Pi
will see it. The paths are relative to `my_iot`, so go there first.
The first `curl` must print 403 (no certificate), the second 200:

```sh
cd my_iot                          # from wherever you created it
export SERVER_IP=192.168.1.50      # the same address as before
D=priv/pki/devices/DEMO-0001
ls priv/pki/root_ca.pem $D/bootstrap.cert.pem $D/bootstrap.key.pem

curl -s -o /dev/null -w '%{http_code}\n' --cacert priv/pki/root_ca.pem \
    https://$SERVER_IP:4443/.well-known/soot/contract
curl -s -o /dev/null -w '%{http_code}\n' --cacert priv/pki/root_ca.pem \
    --cert $D/bootstrap.cert.pem --key $D/bootstrap.key.pem \
    https://$SERVER_IP:4443/.well-known/soot/contract
```

If `ls` reports a missing file, you are not in `my_iot` (newer `curl`
versions then say `option --cacert: is badly used here`). A printed
`000` means nothing answered on that address and port: the server is
not running, or the firewall blocks 4443.

If `curl` complains about the certificate, step 4 did not take: the
address in the URL and the one in the certificate differ.

## Part 2: the device

Work next to `my_iot`, in a new terminal.

### 7. Generate the firmware project

```sh
export SERVER_IP=192.168.1.50
mix archive.install hex nerves_bootstrap

mix igniter.new my_device --with nerves.new \
    --install soot_device@github:soot-iot/soot_device --yes
cd my_device
```

Give it the first demo device's credentials and the backend's CA
certificates. They are copied into `rootfs_overlay/etc/soot/` and end
up in the firmware image:

```sh
PKI=../my_iot/priv/pki
cat $PKI/root_ca.pem $PKI/intermediate_ca.pem > trust.pem
mix soot_device.install --yes \
    --bootstrap-cert $PKI/devices/DEMO-0001/bootstrap.cert.pem \
    --bootstrap-key  $PKI/devices/DEMO-0001/bootstrap.key.pem \
    --trust-pem trust.pem
ls rootfs_overlay/etc/soot         # bootstrap.key  bootstrap.pem  trust.pem
```

### 8. Add the 3A+ target and your WiFi

The Nerves project template does not list the 3A+. In `mix.exs`, add
`:rpi3a` to `@all_targets` and its system to the dependencies:

```elixir
  @all_targets [
    ...
    :rpi3,
    :rpi3a,
    ...
  ]

      {:nerves_system_rpi3, "~> 2.0", runtime: false, targets: :rpi3},
      {:nerves_system_rpi3a, "~> 2.2", runtime: false, targets: :rpi3a},
```

(`rpi3` is the 64-bit system for the 3 B / B+; the A+ has its own.)

In `config/target.exs`, set your country code and replace the `wlan0`
entry with your network:

```elixir
config :vintage_net,
  regulatory_domain: "SE",
  config: [
    {"usb0", %{type: VintageNetDirect}},
    {"eth0", %{type: VintageNetEthernet, ipv4: %{method: :dhcp}}},
    {"wlan0",
     %{
       type: VintageNetWiFi,
       vintage_net_wifi: %{
         networks: [%{key_mgmt: :wpa_psk, ssid: "your network", psk: "your passphrase"}]
       },
       ipv4: %{method: :dhcp}
     }}
  ]
```

### 9. Build and burn

The device's settings are read from the environment when the firmware
is built (see `config/config.exs`):

```sh
export MIX_TARGET=rpi3a
export MY_DEVICE_SERIAL=DEMO-0001
export MY_DEVICE_ENROLL_URL=https://$SERVER_IP:4443/enroll
export MY_DEVICE_CONTRACT_URL=https://$SERVER_IP:4443/.well-known/soot/contract
export SOOT_ENROLLMENT_TOKEN=$(cat ../my_iot/priv/pki/devices/DEMO-0001/enrollment_token)

mix deps.get
mix firmware                       # about 40 MB
mix burn                           # with the microSD card inserted
```

Put the card in the Pi and power it.

### 10. Watch it arrive

The Pi joins the WiFi, sets its clock over NTP, enrolls, fetches the
contract, and starts sampling. The CPU and memory streams upload every
five minutes, the disk stream every fifteen, so allow six or seven
minutes after boot.

On your machine, in `my_iot`:

```sh
# enrolled? state goes from bootstrapped to operational
PGPASSWORD=postgres psql -h 127.0.0.1 -p 56432 -U postgres -d my_iot_dev \
    -c "select serial, state from devices order by serial"

# telemetry
ch() { curl -s "http://localhost:58123/?user=soot&password=soot&database=telemetry" --data-binary "$1"; }
ch "SELECT count() FROM telemetry_cpu"
ch "SELECT ts, device_id, sequence, load_1m FROM telemetry_cpu ORDER BY ts DESC LIMIT 5 FORMAT PrettyCompact"
```

The same is in the admin UI, signed in as in step 6:

* `http://localhost:4000/admin/devices` lists the five demo devices.
  `DEMO-0001` turns from `bootstrapped` to `operational` when the Pi
  has enrolled (reload the page to see it). Its serial is a link.
* The device's page shows its state, the bootstrap certificate it was
  built with and the operational certificate it was issued, one ingest
  session per stream with the time and size of the last upload, and
  the latest ten rows of each stream. It reads again every five
  seconds, so leave it open and the first batch appears by itself.
* `http://localhost:4000/admin/telemetry` shows every stream with its
  row count, the time of the newest row and the latest fifty rows,
  newest first, also refreshed every five seconds. Before the first
  upload each stream says "No rows yet".

The device's page is also where you act on it. Quarantine makes the
backend refuse its uploads (`403 device_not_operational`) until you
press Unquarantine; Retire revokes its certificates for good, and asks
first. On the telemetry page, Pause makes the backend refuse uploads to
that one stream until you press Resume. The Pi keeps what it could not
deliver and sends it once it is let in again.

On the Pi (`ssh nerves.local`, or the address your router gave it):

```elixir
MyDevice.Device.health()                    # on-device anomaly detection status
Mobius.info()                               # the metrics stored on the device
MyDevice.Device.report_weather(21.5, 40.0)  # one row on the immediate stream
```

The last line uploads at once rather than in a batch; the row is in
`telemetry_outdoor_temperature` a moment later.

## Troubleshooting

**Nothing reaches the backend.** On the Pi, `RingLogger.next` shows the
device's log.

* `waiting for enrollment` and nothing after: the enroll request is
  failing. From the Pi, `:gen_tcp.connect(~c"<SERVER_IP>", 4443, [])`
  tells you whether the port is reachable at all (firewall, wrong
  network, wrong address).
* One `Certificate Expired` right after boot, then nothing more: the
  Pi tried to enroll before its clock was set, so the server's
  certificate looked like it was from the future. It retries and
  succeeds once NTP has answered. If it keeps repeating,
  `NervesTime.synchronized?()` is `false`: the Pi cannot reach an NTP
  server.
* Another TLS or hostname error: the address in `MY_DEVICE_ENROLL_URL` is
  not the one the certificate from step 4 names, or the backend was
  started without the two `SOOT_TLS_*` variables from step 6.
* `invalid_token` (HTTP 403) from `/enroll`: the token has been used.
  Tokens work once. Rebuild with the next demo device: its files from
  `priv/pki/devices/DEMO-0002/` in step 7 (delete
  `rootfs_overlay/etc/soot/` first; the installer does not overwrite
  existing files), and `MY_DEVICE_SERIAL=DEMO-0002` plus its token in
  step 9.
* Enrolled, but no rows: nothing is uploaded until the Pi's clock is
  set. `NervesTime.synchronized?()` must be `true`; it needs to reach
  an NTP server.

**`mix firmware` fails with "Unexpected executable format".** A
dependency was compiled for another target or for the host earlier.
`rm -rf _build/rpi3a_dev` and run `mix firmware` again.

**`mix soot_device.install` reports "File already exists".** You have
an older `soot_device`; `mix deps.update soot_device` and run it
again, or copy the three files into `rootfs_overlay/etc/soot/` by
hand as `bootstrap.pem`, `bootstrap.key` and `trust.pem`.

**A changed setting has no effect.** The `MY_DEVICE_*` variables and
the enrollment token are compiled into the firmware. Change them, then
`mix firmware` and `mix burn` (or `mix upload` over SSH) again.

**Starting over.** Remove the containers with
`docker compose -p soot -f soot/scripts/docker-compose.base.yml down -v`,
delete the `my_iot` directory, and begin again at step 1. A device
that has already enrolled keeps its identity on its data partition, so
burn the card again as well.

## Where to go from here

* The device module is `lib/my_device/device.ex`: streams, what is
  batched and what is sent at once, the sampler. The
  [`soot_device` README](https://github.com/soot-iot/soot_device)
  describes the DSL, outage behaviour and health detection.
* The matching stream declarations on the backend are under
  `lib/my_iot/telemetry/`. After changing one, run
  `mix soot_telemetry.migrate` and `mix soot.contracts.build` again.
* MQTT, device shadow and commands: the "MQTT broker" section of the
  [README](../README.md).
