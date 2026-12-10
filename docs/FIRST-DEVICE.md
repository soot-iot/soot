# A first device, end to end

A backend on your own machine and one device that enrolls with it and
uploads telemetry. The device is a Nerves board (a Raspberry Pi, a
BeagleBone, a PC) or, if you have no hardware at hand, a process on
the same machine. About an hour with a board, most of it waiting for
builds.

**How far this has been tested.** Every backend command below was run
on Linux with Elixir 1.20 / OTP 29, with a server certificate issued
for an IP address.

* Device on the build machine (step 9a): the whole flow. It enrolled,
  fetched the contract, and its CPU, memory and disk batches and a row
  on the immediate stream arrived in ClickHouse.
* Raspberry Pi 3 A+ (`rpi3a`): the whole flow on a physical board. It
  joined the WiFi, set its clock, enrolled, fetched the contract and
  uploaded CPU, memory and disk batches, with the backend on another
  subnet of the same network. On-device health detection ran.
* Every other target in the table in step 9b: `mix firmware` builds
  an image. None of them has been booted with it. Wired Ethernet in
  particular is the configuration Nerves generates, not something
  tried here.
* `qemu_aarch64`: the firmware boots in QEMU and the device starts
  (the project's QEMU tests pass). It has not talked to a backend
  from there.

MQTT (device shadow and commands) is left out here. It needs a broker
and the `emqtt` client in the device project, and that has not been
run on a board yet. The device runs without it and logs that shadow
and commands are off.

## What you need

* Elixir 1.18 or later, Docker, `git`, `openssl`.
* Your machine's IP address on the network the device will be on. The
  device checks that the server's certificate was issued for the
  address it connects to, so pick the address now and use it
  everywhere. If it changes later, repeat step 4 and rebuild the
  firmware. A host name works too, see step 4.

```sh
export SERVER_IP=192.168.1.50      # your machine's LAN address
```

For a board, also:

* `fwup`, `squashfs-tools`, and an SSH public key in `~/.ssh` (the
  Nerves project refuses to build without one). See the
  [Nerves installation guide](https://nerves.hexdocs.pm/installation.html).
* A board from the table in step 9b and what it boots from, for most
  of them a microSD card.
* A network that both the board and your machine are on, with a route
  to the internet: the board sets its clock over NTP before it can
  enroll. Wired Ethernet where the board has it, otherwise WiFi.
* TCP port 4443 open on your machine's firewall for that network.
  Nothing else has to be reachable from the device.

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

`gettext@1.0.2`: `cinder` 0.18.1 (the admin tables) requires
`gettext ~> 1.0.0` and `phx.new` locks 1.1.0; without the pin dependency
resolution fails. Drop it once cinder 0.18.2 is on Hex.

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

`mix ash_pki.init` made a server certificate for `localhost`, which a
device connecting to `SERVER_IP` would reject. Issue one for
`SERVER_IP`:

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

### 5. Telemetry tables, a rollup, and the contract

```sh
mix soot_telemetry.migrate         # ClickHouse tables, one per telemetry stream
mix soot_segments.migrate          # rollups ("segments") on top of them

mix soot.contracts.build --signing-ca intermediate
```

The first creates `telemetry_cpu`, `telemetry_memory`, `telemetry_disk`
and `telemetry_outdoor_temperature` from the stream modules under
`lib/my_iot/telemetry/`.

The second creates the one segment the installer generated,
`lib/my_iot/segments/cpu_five_minute.ex`: average and 95th percentile
of the one-minute load per device in five-minute buckets, which
ClickHouse keeps up to date as uploads arrive (a materialized view
into the table `segment_cpu_five_minute_v1`). It prints `created table
and view over telemetry_cpu`; run again, it prints `up to date`.

The contract is what a device fetches after enrolling: which
telemetry streams exist and what their columns are. The task prints
the streams and MQTT declarations it found in the project.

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

Open a second terminal and check the device listener the way a device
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

### 7. Generate the device project

```sh
export SERVER_IP=192.168.1.50
mix archive.install hex nerves_bootstrap

mix igniter.new my_device --with nerves.new \
    --install soot_device@github:soot-iot/soot_device --yes
cd my_device
```

Give it one demo device's credentials and the backend's CA
certificates. They are copied into `rootfs_overlay/etc/soot/` and end
up in the firmware image:

```sh
export DEVICE=DEMO-0001
PKI=../my_iot/priv/pki
cat $PKI/root_ca.pem $PKI/intermediate_ca.pem > trust.pem
mix soot_device.install --yes \
    --bootstrap-cert $PKI/devices/$DEVICE/bootstrap.cert.pem \
    --bootstrap-key  $PKI/devices/$DEVICE/bootstrap.key.pem \
    --trust-pem trust.pem
ls rootfs_overlay/etc/soot         # bootstrap.key  bootstrap.pem  trust.pem
```

A demo device enrolls once; that uses up its token. For another
device, and when you move from the host run in step 9a to a board,
take the next one (`DEMO-0002`, ...): delete `rootfs_overlay/etc/soot/`
(the installer does not overwrite existing files), change `DEVICE`,
run the block above again and repeat step 8.

### 8. Settings

The device reads its settings from the environment, in
`config/config.exs`. For firmware that happens when it is built, so
they are fixed in the image.

```sh
export MY_DEVICE_SERIAL=$DEVICE
export MY_DEVICE_ENROLL_URL=https://$SERVER_IP:4443/enroll
export MY_DEVICE_CONTRACT_URL=https://$SERVER_IP:4443/.well-known/soot/contract
export SOOT_ENROLLMENT_TOKEN=$(cat ../my_iot/priv/pki/devices/$DEVICE/enrollment_token)
```

Now either run the device on this machine (9a) or build firmware for a
board (9b). 9a needs no hardware and takes a minute, so it is also a
quick way to find out whether the backend is set up right before you
wait for a firmware build.

### 9a. Run it on this machine

Without `MIX_TARGET`, Mix builds for the host. The generated project
does not start the device there by itself, because the credentials and
the data directory are at paths that exist on a board (`/etc/soot`,
`/data/soot`). Point it at a local data directory and start it by hand
with the files from step 7:

```sh
MY_DEVICE_PERSISTENCE_DIR=$PWD/host_data iex -S mix
```

```elixir
etc = "rootfs_overlay/etc/soot"

MyDevice.Device.start_link(
  MyDevice.SootDeviceConfig.device_opts(
    bootstrap_cert: File.read!("#{etc}/bootstrap.pem"),
    bootstrap_key: File.read!("#{etc}/bootstrap.key"),
    trust_pems: [File.read!("#{etc}/trust.pem")]
  )
)
```

It enrolls and fetches the contract within a few seconds. Leave the
session open and go to step 10; the calls listed there under "On the
device" work in this session.

The operational certificate and the device's stored metrics are in
`host_data/`. With that directory in place, the same two commands
later carry on as the same device without enrolling again.

### 9b. Build firmware for a board

**Target.** `MIX_TARGET` selects the board:

| `MIX_TARGET` | Board | Network on the board |
|---|---|---|
| `rpi` | Raspberry Pi A+, B, B+ | Ethernet on the B and B+ |
| `rpi0` | Raspberry Pi Zero, Zero W | WiFi on the Zero W |
| `rpi0_2` | Raspberry Pi Zero 2 W | WiFi |
| `rpi2` | Raspberry Pi 2 B | Ethernet |
| `rpi3` | Raspberry Pi 3 B, 3 B+ | Ethernet, WiFi |
| `rpi3a` | Raspberry Pi 3 A+ | WiFi |
| `rpi4` | Raspberry Pi 4 | Ethernet, WiFi |
| `rpi5` | Raspberry Pi 5 | Ethernet, WiFi |
| `bbb` | BeagleBone Black, Green, PocketBeagle | Ethernet on the Black and Green |
| `x86_64` | 64-bit PC | Ethernet |
| `mangopi_mq_pro` | MangoPi MQ-Pro | see the system's documentation |
| `trellis` | Trellis boards (Nerves Starter Kit) | see the system's documentation |

```sh
export MIX_TARGET=rpi3a            # yours, from the table
```

These are the targets in `@all_targets` in `mix.exs`, each with a
`nerves_system_<target>` dependency. The system's documentation (for
example [nerves_system_rpi4](https://hexdocs.pm/nerves_system_rpi4))
says which board revisions and peripherals it supports, where its
console is and what it boots from. The network column is what the
board has, not what was tried here.

**Network.** The generated `config/target.exs` brings up wired
Ethernet (`eth0`) with DHCP. A board on a cable needs no change.

For WiFi, set your country code and replace the `wlan0` entry in
`config/target.exs` with your network:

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

Boards without an Ethernet port, such as the 3 A+ and the Zeros, need
this. The `usb0` entry is a direct USB link to your machine on boards
with a USB device port. It is enough for `ssh nerves.local`, but it
gives the board no route to an NTP server or to `SERVER_IP`, so it
does not replace WiFi here.

**Build and write.**

```sh
mix deps.get
mix firmware                       # 30 to 60 MB; the first build downloads the system
mix burn                           # with the microSD card inserted
```

`mix burn` lists the removable drive it found and asks before it
writes. Put the card in the board, connect the network cable if it
uses one, and power it.

A board that does not boot from a microSD card (a PC, a BeagleBone
set to boot from its eMMC) takes the same image another way; its
system's documentation says how.

### 10. Watch it arrive

A board joins the network, sets its clock over NTP, enrolls, fetches
the contract, and starts sampling. The CPU and memory streams upload
every five minutes, the disk stream every fifteen, so allow six or
seven minutes after boot (or after the call in step 9a).

On your machine, in `my_iot`:

```sh
# enrolled? state goes from bootstrapped to operational
PGPASSWORD=postgres psql -h 127.0.0.1 -p 56432 -U postgres -d my_iot_dev \
    -c "select serial, state from devices order by serial"

# telemetry
ch() { curl -s "http://localhost:58123/?user=soot&password=soot&database=telemetry" --data-binary "$1"; }
ch "SELECT count() FROM telemetry_cpu"
ch "SELECT ts, device_id, sequence, load_1m FROM telemetry_cpu ORDER BY ts DESC LIMIT 5 FORMAT PrettyCompact"

# the segment from step 5: the same rows in five-minute buckets
ch "SELECT bucket, device_id, countMerge(samples_state) AS samples,
           round(avgMerge(load_1m_avg_state), 2) AS load_avg,
           round(quantileTDigestMerge(0.95)(load_1m_p95_state), 2) AS load_p95
    FROM segment_cpu_five_minute_v1
    GROUP BY bucket, device_id ORDER BY bucket DESC LIMIT 5 FORMAT PrettyCompact"
```

`samples` summed over all buckets is the row count of `telemetry_cpu`.
The columns of a segment table hold aggregation states, which is why
they are read through `countMerge`, `avgMerge` and
`quantileTDigestMerge`; `SootSegments.Query.sql(MyIot.Segments.CpuFiveMinute)`
writes that query for you.

The devices and the telemetry rows are also in the admin UI, signed in
as in step 6:

* `http://localhost:4000/admin/devices` lists the five demo devices.
  Yours turns from `bootstrapped` to `operational` when it has
  enrolled; the table reads again every ten seconds. Its serial is a
  link.
* The device's page shows its state, its shadow, the bootstrap
  certificate it was built with and the operational certificate it was
  issued, one ingest session per stream with the time and size of the
  last upload, and per stream a chart of each numeric column and the
  latest ten rows. It reads again every five seconds, so leave it open
  and the first batch appears by itself. `1h`, `6h`, `24h` and `7d`
  above the charts set their time range; a line stops where samples
  are missing.
* `http://localhost:4000/admin/telemetry` shows one stream at a time
  (the tabs at the top carry each stream's row count): charts of its
  numeric columns with a line per device, and the latest fifty rows,
  newest first, also refreshed every five seconds. Before the first
  upload a stream says "No rows yet".
* `http://localhost:4000/admin/segments` lists the rollup from step 5;
  its name opens a chart per metric (average, 95th percentile, sample
  count) in the segment's own five-minute buckets.

Without a broker (this guide leaves MQTT out) the shadow panel on the
device's page says that the backend has no MQTT connection: a desired
value you set there is stored but not delivered, and the `ping` button
is disabled.

The device's page is also where you act on it. Quarantine makes the
backend refuse its uploads (`403 device_not_operational`) until you
press Unquarantine (a device quarantined before it enrolled goes back
to waiting for its enrollment); Retire revokes its certificates for
good, and asks first. On the telemetry page, Pause makes the backend refuse uploads to
that one stream until you press Resume. The device keeps what it could
not deliver and sends it once it is let in again.

On the device (`ssh nerves.local` or the address your router gave the
board; the `iex` session of step 9a):

```elixir
MyDevice.Device.health()                    # on-device anomaly detection status
Mobius.info()                               # the metrics stored on the device
MyDevice.Device.report_weather(21.5, 40.0)  # one row on the immediate stream
```

The last line uploads at once rather than in a batch; the row is in
`telemetry_outdoor_temperature` a moment later.

`health()` watches three measurements of the BEAM itself: memory,
process count and run queue. Each needs 60 one-minute windows without a
change of level before it is watched, so for the first hour after boot
all three read `detection: :learning`, and each entry's `explanation`
says how far along it is. On a Raspberry Pi 3 A+ the process count and
the run queue were `:active` an hour after boot and memory, which climbs
for most of the first hour, between an hour and a half and a little over
two hours. After that a healthy device reads `level: :ok` and
`findings: []`. A restart starts the learning again unless the device
was away for less than three minutes. The
[`soot_device` README](https://github.com/soot-iot/soot_device#health)
has the details and how to watch your own metrics.

## Troubleshooting

**Nothing reaches the backend.** On a board, `RingLogger.next` shows
the device's log. On the host it is printed in the `iex` session.

* `waiting for enrollment` and nothing after: the enroll request is
  failing. From the device, `:gen_tcp.connect(~c"<SERVER_IP>", 4443, [])`
  tells you whether the port is reachable at all (firewall, wrong
  network, wrong address).
* One `Certificate Expired` right after boot, then nothing more: the
  board tried to enroll before its clock was set, so the server's
  certificate looked like it was from the future. It retries and
  succeeds once NTP has answered. If it keeps repeating,
  `NervesTime.synchronized?()` is `false`: the board cannot reach an
  NTP server.
* Another TLS or hostname error: the address in `MY_DEVICE_ENROLL_URL` is
  not the one the certificate from step 4 names, or the backend was
  started without the two `SOOT_TLS_*` variables from step 6.
* `invalid_token` (HTTP 403) from `/enroll`: the token has been used.
  Tokens work once. Take the next demo device as described at the end
  of step 7 and build again.
* Enrolled, but no rows: nothing is uploaded until the board's clock
  is set. `NervesTime.synchronized?()` must be `true`; it needs to
  reach an NTP server.

**The board does not get on the network.** `VintageNet.info` on the
board lists each interface and its state. Without a network you reach
its console on HDMI, a serial port or the USB link, depending on the
board.

**`health()` stays in `:learning` for hours, or an idle board reports
`drifting_up` on `soot_device.vm.process_count`.** The firmware was built
with a `soot_device` from before its self-metrics had tolerances. In the
device project run `mix deps.update soot_device`, then `mix firmware` and
`mix upload` (or `mix burn`) again.

**`mix firmware` fails with "Unexpected executable format".** A
dependency in the build directory was compiled for another
architecture: for the host, or for a different system under the same
target name. Remove the target's build directory,
`rm -rf _build/${MIX_TARGET}_dev`, and run `mix firmware` again.

**`mix firmware` says `$NERVES_SYSTEM is not set`.** `MIX_TARGET`
names a target that `mix.exs` does not list. `rpi3a` is missing from
projects generated before `soot_device` added it: run
`mix deps.update soot_device` and `mix soot_device.install --yes` (it
adds the target and its system to `mix.exs` and leaves the rest), then
`mix deps.get`.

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
burn the card again as well; for the host run, delete `host_data/`.

## Where to go from here

* The device module is `lib/my_device/device.ex`: streams, what is
  batched and what is sent at once, the sampler. The
  [`soot_device` README](https://github.com/soot-iot/soot_device)
  describes the DSL, outage behaviour and health detection.
* The matching stream declarations on the backend are under
  `lib/my_iot/telemetry/`. After changing one, run
  `mix soot_telemetry.migrate` and
  `mix soot.contracts.build --signing-ca intermediate` again.
* Segments are under `lib/my_iot/segments/` and listed in
  `config/config.exs` (`config :soot_segments, segments: [...]`). Add a
  metric to the generated one, or a module of your own to the list, and
  run `mix soot_segments.migrate`: a new or changed segment gets a
  table of its own and is filled from the rows already in the stream's
  table, so it answers for the past as well. `mix soot.clickhouse.migrate`
  runs the stream and the segment migration in one go. The
  [`soot_segments` README](https://github.com/soot-iot/soot_segments)
  has the DSL and what the backfill guarantees.
* `mix test` in `my_device` runs the generated host tests against an
  in-process backend. The project also has a `qemu_aarch64` target and
  tests that boot the firmware in QEMU, without a board:
  `MIX_TARGET=qemu_aarch64 MIX_ENV=test mix firmware`, then
  `mix test --include qemu`.
* MQTT, device shadow and commands: the "MQTT broker" section of the
  [README](../README.md).
