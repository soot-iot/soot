# A first device, end to end

A backend on your own machine and one device that enrolls with it,
uploads telemetry and is on MQTT: it reports its shadow, takes a desired
state from the backend and answers a command. The device is a Nerves
board (a Raspberry Pi, a BeagleBone, a PC), the same firmware in a QEMU
virtual machine, or, quickest, a process on the same machine. About an
hour with a board, most of it waiting for builds.

**How far this has been tested.** Every backend command below was run
on Linux with Elixir 1.20 / OTP 29, with a server certificate issued
for an IP address and Mosquitto 2.1 as the broker.

* Firmware in QEMU (`qemu_aarch64`, step 9c): the whole flow. It
  enrolled, fetched the contract, connected to the broker over mutual
  TLS with the certificate enrollment issued it, and reported its
  shadow; a desired `identify` set in the admin UI came back as
  reported ("in sync"), and `ping` sent from the admin UI was answered.
  Its CPU, memory and disk batches and a row on the immediate stream
  arrived in ClickHouse. With the broker stopped at boot it uploaded
  all the same and connected once the broker was back; it reconnected
  after a broker restart; after a restart of its own it carried on as
  the same device. The integration test (`scripts/integration_e2e.sh`,
  stage `qemu-flow`) repeats most of this on every push, with Mosquitto
  and with EMQX.
* Device on the build machine (step 9a): the whole flow, MQTT included.
* Raspberry Pi 3 A+ (`rpi3a`): on a physical board, everything except
  MQTT. It joined the WiFi, set its clock, enrolled, fetched the
  contract and uploaded CPU, memory and disk batches, with the backend
  on another subnet of the same network; on-device health detection
  ran. That was before the device had MQTT switched on. **MQTT has not
  been run on a physical board yet.** Firmware with MQTT builds for
  `rpi3a`, and it is the code that runs in QEMU, but nobody has watched
  a board connect to a broker.
* Every other target in the table in step 9b: `mix firmware` builds
  an image. None of them has been booted with it. Wired Ethernet in
  particular is the configuration Nerves generates, not something
  tried here.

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
* TCP ports 4443 (enrollment, contract, telemetry) and 8883 (MQTT)
  open on your machine's firewall for that network. Nothing else has
  to be reachable from the device.

For the QEMU virtual machine instead of a board: `qemu-system-aarch64`
(the `qemu-system-arm` package on Debian and Ubuntu), `fwup`,
`squashfs-tools` and the SSH key. No card, no network setup.

All commands in one part of this guide are meant for the same
terminal, so the `export`s stay in effect.

## Part 1: the backend

### 1. Postgres, ClickHouse and an MQTT broker

The compose files in this repository start all three. The database
ports below are deliberately not the defaults, so they cannot collide
with a Postgres or ClickHouse you already run.

```sh
git clone https://github.com/soot-iot/soot.git
export SOOT_E2E_POSTGRES_PORT=56432 SOOT_E2E_CH_HTTP_PORT=58123 SOOT_E2E_CH_TCP_PORT=59000
export SOOT_E2E_MQTTS_BIND=$SERVER_IP
docker compose -p soot -f soot/scripts/docker-compose.base.yml \
    -f soot/scripts/docker-compose.mosquitto.yml up -d --wait
```

The broker is Mosquitto, with two listeners: 8883 on `SERVER_IP` for
devices, which will require a client certificate, and 1883 on loopback
for the backend, by password. As started here it lets nobody in; step
5 gives it its configuration. (EMQX works as well and can check more;
the "MQTT broker" section of the [README](../README.md) has both.)

This Postgres keeps its data in memory: stopping the container
discards it, and you start again from step 3. Fine for a trial.

Tell the backend where everything is (keep these exported whenever you
run a `mix` command in `my_iot`):

```sh
export SOOT_CH_URL=http://localhost:58123
export SOOT_CH_USER=soot SOOT_CH_PASSWORD=soot SOOT_CH_DATABASE=telemetry
export SOOT_BROKER_HOST=$SERVER_IP            # the broker address devices are told
export SOOT_MQTT_URL=mqtt://localhost:1883    # the backend's own connection to the broker
export SOOT_MQTT_PASSWORD=backend-secret      # its password there; your choice
```

### 2. Generate the backend

```sh
mix archive.install hex igniter_new      # each asks before it installs; answer Y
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
`SERVER_IP`. The backend's device listener and, in this guide, the
broker both present it:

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

### 5. Telemetry tables, a rollup, the contract, the broker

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
telemetry streams exist and what their columns are, where the broker
is (`SOOT_BROKER_HOST`, port 8883), and the MQTT topics of the shadow
and the commands the project declares (`lib/my_iot/devices/`). The
task prints the streams and MQTT declarations it found.

**The broker.** Its configuration comes from the same declarations:

```sh
mix soot.broker.gen_config --out priv/broker/mosquitto --mosquitto-only \
    --backend-user backend --broker-dir /mosquitto/config/soot \
    --backend-listener 1883 --persistence-dir /mosquitto/data \
    --server-cert priv/pki/device_listener_chain.pem \
    --server-key priv/pki/device_listener.key.pem

docker cp priv/broker/mosquitto/. soot_e2e_mosquitto:/mosquitto/config/soot
docker exec soot_e2e_mosquitto mosquitto_passwd -b -c \
    /mosquitto/config/soot/mosquitto.passwd backend "$SOOT_MQTT_PASSWORD"
docker restart soot_e2e_mosquitto
```

The task writes a directory with everything Mosquitto needs:
`mosquitto.conf`, the access control list `mosquitto.acl`, the CA
certificates a client certificate must come from, and the server
certificate and key from step 4. The next two commands copy it into
the container and create the backend's user there; the restart makes
Mosquitto run that configuration.

What it enforces: on 8883 a client needs a certificate from your CA,
and a device reaches only the topics that carry its own device id (its
shadow, its commands), for which the ACL takes the device id from the
certificate. The user `backend` on 1883 may use every topic. What
Mosquitto cannot do is ask the backend whether a device is still
welcome; see step 10 on quarantine.

Check that the broker presents the certificate and accepts one from
your CA. This must print `Verify return code: 0 (ok)`:

```sh
D=priv/pki/devices/DEMO-0001
openssl s_client -connect $SERVER_IP:8883 -CAfile priv/pki/root_ca.pem \
    -cert $D/bootstrap.cert.pem -key $D/bootstrap.key.pem \
    -verify_return_error </dev/null 2>/dev/null | grep "Verify return code"
```

### 6. Start it

```sh
SOOT_TLS_CERT=priv/pki/device_listener_chain.pem \
SOOT_TLS_KEY=priv/pki/device_listener.key.pem \
mix phx.server
```

The log must show `MyIot.Mqtt: connected to the MQTT broker` within a
few seconds: the backend's own connection, as the user `backend` from
step 5. Without it, see "The backend is not on the broker" under
Troubleshooting.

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

MQTT needs no setting. The device learns the broker's address from
the contract and connects as itself: its device id as client id, the
certificate enrollment issued it. (`MY_DEVICE_MQTT=false` builds a
device without MQTT; its shadow and commands then do not run.)

Now run the device on this machine (9a), build firmware for a board
(9b), or boot the firmware in a virtual machine (9c). 9a needs no
hardware and takes a minute, so it is also a quick way to find out
whether the backend is set up right before you wait for a firmware
build. Each of the three uses up one demo device.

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

It enrolls, fetches the contract and connects to the broker within a
few seconds; the session prints `soot_device_protocol enrolled: ...`
and `soot_device_protocol mqtt: connected to <SERVER_IP>:8883`. Leave
the session open and go to step 10; the calls listed there under "On
the device" work in this session.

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

### 9c. Boot the firmware in QEMU

The `qemu_aarch64` target is the same firmware for a virtual machine:
no board, no card, no network to set up. QEMU's user-mode network
gives the VM a route to `SERVER_IP` and to the internet.

```sh
export MIX_TARGET=qemu_aarch64
mix deps.get
mix firmware
mix nerves.gen.qemu
```

`mix nerves.gen.qemu` writes the firmware to a disk image
(`virtual-disk.img`) and prints a `qemu-system-aarch64` command. Run
that command in this directory. The terminal becomes the device's
console and ends at an `iex` prompt after about ten seconds; from
another terminal, `ssh -p 10022 localhost` gives you a second one.
Ctrl-A, then X, stops the VM.

The VM keeps its identity in the disk image: start the same command
again and it carries on as the same device. `mix nerves.gen.qemu`
writes a fresh image, which needs the next demo device.

### 10. Watch it arrive

A board joins the network, sets its clock over NTP, enrolls, fetches
the contract, connects to the broker and starts sampling. The CPU and
memory streams upload every five minutes at the latest, the disk
stream every fifteen, so allow six or seven minutes after boot (or
after the call in step 9a). Enrollment and MQTT take seconds.

On your machine, in `my_iot`:

```sh
# enrolled? state goes from bootstrapped to operational
PGPASSWORD=postgres psql -h 127.0.0.1 -p 56432 -U postgres -d my_iot_dev \
    -c "select serial, state from devices order by serial"

# on MQTT? "reported" fills in when the device connects to the broker
PGPASSWORD=postgres psql -h 127.0.0.1 -p 56432 -U postgres -d my_iot_dev \
    -c "select d.serial, s.desired, s.reported from device_shadows s join devices d on d.id = s.device_id order by d.serial"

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

**Shadow and commands.** The shadow panel on the device's page is the
MQTT side. Its badge reads "MQTT connected" (that is the backend's
connection), and once the device is on the broker the table shows what
it reported: `firmware_version` and `uptime_s`, which it sends again
every minute, and `identify`.

* Type `true` into the field next to `identify` and press Set. The
  page says "Desired identify set to true." and the row reads
  "differs" until the device has applied the value and reported it
  back, which takes a second or two; the page reads again every five
  seconds, and the row then says "in sync". `MyDevice.Device.handle_identify/2` in
  `lib/my_device/device.ex` is where the device decides what to do
  with it.
* Press "Send ping". The device answers through
  `MyDevice.Device.handle_ping/2` and the page says
  `Command ping answered: "pong"`. For a device that is not connected
  it says, five seconds later, `No answer to ping within 5.0 s: the
  device is offline or does not handle the command.`

A desired value set while the device is away is kept and reaches it
when it connects.

The device's page is also where you act on it. Quarantine makes the
backend refuse its uploads (`403 device_not_operational`) until you
press Unquarantine (a device quarantined before it enrolled goes back
to waiting for its enrollment); Retire revokes its certificates for
good, and asks first. On the telemetry page, Pause makes the backend refuse uploads to
that one stream until you press Resume. The device keeps what it could
not deliver and sends it once it is let in again.

Quarantine does not take the device off this broker. Mosquitto checks
the certificate and nothing else, so a quarantined device stays
connected and still answers `ping`; what the backend does is refuse
its uploads and stop storing what it reports on its shadow. EMQX asks
the backend when a device connects (and keeps the answer for a minute)
and refuses a quarantined or retired device; with Mosquitto you would
give the broker the CA's revocation list (`crlfile`). The "MQTT broker" section
of the [README](../README.md) lists what each broker enforces.

On the device (`ssh nerves.local` or the address your router gave the
board; the `iex` session of step 9a):

```elixir
MyDevice.Device.mqtt_connected?()           # true once it is on the broker
MyDevice.Device.shadow()                    # what it has reported
MyDevice.Device.health()                    # on-device anomaly detection status
Mobius.info()                               # the metrics stored on the device
MyDevice.Device.report_weather(21.5, 40.0)  # one row on the immediate stream
```

`shadow()` returns for example `{:ok, %{"firmware_version" => "0.1.0",
"identify" => true, "uptime_s" => 68}}`: the same values as the
"Reported" column in the admin UI.

`report_weather` uploads at once rather than in a batch; the row is in
`telemetry_outdoor_temperature` a moment later.

The broker being away does not hold anything else up. The device
enrolls, fetches the contract and uploads without it, logs
`mqtt connect failed: :econnrefused` and tries again with growing
pauses of up to five minutes; when the broker is back it connects,
reports its shadow and asks for the desired state. To not wait for the
next attempt: `SootDeviceProtocol.MQTT.Client.reconnect(MyDevice.Device.Runtime.MQTT)`.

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

**Telemetry arrives but the shadow panel shows nothing reported.**
The device is not on the broker. `MyDevice.Device.mqtt_connected?()`
is `false`, and its log says why:

* `mqtt connect failed: :econnrefused`, repeating: nothing listens
  where the device connects. The broker is not running (`docker ps`);
  it was started without `SOOT_E2E_MQTTS_BIND=$SERVER_IP` and so
  listens on loopback only (step 1; `docker port soot_e2e_mosquitto`
  shows where); the firewall blocks 8883; or the contract names
  another address, `localhost` if `SOOT_BROKER_HOST` was not exported
  when you ran `mix soot.contracts.build`
  (`cat priv/contracts/current/broker.json`). For the last, export it
  and run `mix soot.contracts.build --signing-ca intermediate` again;
  the device picks up a new contract within five minutes.
* `mqtt: no broker to connect to; the contract bundle names none (yet)`
  once, right after enrolling, is normal: the contract arrives a moment
  later. If it repeats, the device has no contract; look for a contract
  error above it.

The device retries by itself; you do not need to restart it.

**The backend is not on the broker.** The shadow panel's badge reads
"MQTT not connected", and Set stores a value without delivering it.

* No `MyIot.Mqtt` line in the server's log at all: `SOOT_MQTT_URL`
  was not exported when the server started (step 1).
* `MyIot.Mqtt: no MQTT broker connection (:econnrefused); retrying
  every 5000 ms`: the broker is not running, or step 5's
  `docker restart` did not bring it up. `docker logs soot_e2e_mosquitto`
  says what it stopped at.
* The same line with `{:not_authorized, %{}}`: `SOOT_MQTT_PASSWORD` is
  not the password `mosquitto_passwd` was given in step 5. Run that
  command and the `docker restart` again, or start the server with the
  right one.

The backend keeps trying; it connects without a restart once the
broker lets it in.

**The device uploaded until it was restarted, and nothing since.** The
firmware was built with a `soot_device_protocol` from before
mid-December 2026, which lost the contract over a restart. In the
device project run `mix deps.update soot_device soot_device_protocol`,
then `mix firmware` and `mix upload` (or `mix burn`) again.

**Every upload fails and the backend logs `clickhouse_insert_failed`.**
The backend project locked `ch` 0.10 with a `soot_telemetry` from
before it (projects generated between 11 and 14 December 2026). In
`my_iot`: `mix deps.update soot_telemetry`, and restart the server.

**The firmware in QEMU cannot reach the backend, although step 9a
could.** If your machine's own network is `10.0.2.x` (it is itself a
virtual machine, for instance), `SERVER_IP` collides with the network
QEMU gives its guest, whose own address is `10.0.2.15`. Use another
address of your machine for `SERVER_IP` (the Docker bridge's, say,
`ip -4 addr show docker0`), from step 4 on.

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

**A device project from before MQTT was on by default.** Its
`config/config.exs` reads `System.get_env("MY_DEVICE_MQTT", "false")`.
Run `mix deps.update soot_device soot_device_protocol` (the MQTT
client now comes with them; remove `{:emqtt, ...}` from `mix.exs` if
you added it), change that `"false"` to `"true"`, and build the
firmware again.

**Starting over.** Remove the containers with
`docker compose -p soot -f soot/scripts/docker-compose.base.yml -f soot/scripts/docker-compose.mosquitto.yml down -v`,
delete the `my_iot` directory, and begin again at step 1. A device
that has already enrolled keeps its identity on its data partition, so
burn the card again as well; for the host run, delete `host_data/`;
for QEMU, `mix nerves.gen.qemu` writes a fresh disk image.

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
* Shadow and commands. On the device they are the `shadow` and
  `commands` blocks of `lib/my_device/device.ex`: an `on_change`
  handler per desired attribute, `report` for what the device tells
  the backend, `handle` per command. The declarations they answer to
  are on the backend, `lib/my_iot/devices/device_shadow.ex` and
  `device_commands.ex`; the device takes topics, QoS and payload
  formats from the contract. After changing a declaration, repeat step
  5 from `mix soot.contracts.build` on. From code, the backend sets a
  desired state with `SootCore.Shadows.put_desired/3` and sends a
  command with `MyIot.Mqtt.send_command/3`; the "MQTT broker" section
  of the [README](../README.md) has both, what each broker enforces,
  and the EMQX setup.
* `mix test` in `my_device` runs the generated host tests against an
  in-process backend. The project also has tests that boot the
  `qemu_aarch64` firmware in QEMU without a backend:
  `MIX_TARGET=qemu_aarch64 MIX_ENV=test mix firmware`, then
  `mix test --include qemu`.
* `scripts/integration_e2e.sh` in this repository does this guide
  unattended, against Mosquitto or EMQX: backend, broker, a host-run
  device, then the firmware in QEMU (stage `qemu-flow`).
