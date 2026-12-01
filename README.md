# summareader-sync-server

A self-hosted server that keeps a SummaReader library in step across your own
devices.

It stores opaque ciphertext against sequence numbers and holds no keys, so it
cannot read a word of what it carries. No search, no unread counts, no web
reader — it has nothing to build them from.

There is no hosted service to sign up for. The only sync server is one you
run yourself — this one.

---

## Install

### Downloads

Built releases are on the [Releases](../../releases/latest) page.

| | For | File |
|---|---|---|
| **Console, Linux** | a desktop, with a window | `SummaReaderSync-<version>-x86_64.AppImage` |
| **Headless** | a server reached over the network | `summareader-sync-headless-<os>-<arch>.tar.gz` (`.zip` on Windows) |
| **Console, Windows** | a desktop, with a window | `summareader-sync-console-windows-x64-setup.exe` |
| Console, Linux, unpacked | packaging it yourself | `summareader-sync-console-linux-x64.tar.gz` |

On Linux the AppImage is the one to take:

```sh
chmod +x SummaReaderSync-*-x86_64.AppImage
./SummaReaderSync-*-x86_64.AppImage
```

No repository, no package manager, no root — one file. It offers once to add
itself to your applications menu, and it updates itself: **Configuration → This
program → Check for updates** asks GitHub for the newest release and replaces
the file. Nothing is checked until you press it.

Only one console runs at a time. Start a newer download while the old console
is open and the old one asks to switch to it; **Switch** closes it and starts
the new one. Add `--install` to put the new one in the menu without the
question:

```sh
./SummaReaderSync-*-x86_64.AppImage --install
```

It needs FUSE to mount itself, which every desktop has; if yours does not, run
it with `--appimage-extract-and-run`, or take the tarball.

On a Mac, take `SummaReaderSync-*.dmg` when the release has one: open it and
drag the app to Applications. It is signed and notarized, carries its own
server, and keeps its library where a headless server on the same Mac does
(`~/Library/Application Support/summareader-sync`). It does not update itself;
download the next one. Releases made without the signing keys have no `.dmg`.

Headless bundles are built for `linux-amd64`, `linux-arm64`, `darwin-amd64`,
`darwin-arm64` and `windows-amd64`. The darwin binaries are signed and
notarized when the release's Mac job ran, so a Mac starts them without a
warning (it checks with Apple online the first time). Neither kind needs this
repository.

### Headless bundle — systemd user service (Linux)

```sh
tar -xzf summareader-sync-headless-linux-amd64.tar.gz
cd summareader-sync-headless-linux-amd64
./install.sh
```

Defaults: `BIN_DIR=~/.local/bin`, `DATA_DIR=~/.local/share/summareader-sync`,
`ADDR=127.0.0.1:8099`. Set any of them to override.

```sh
BIN_DIR=/opt/bin DATA_DIR=/srv/sync ADDR=0.0.0.0:8099 ./install.sh
sudo loginctl enable-linger "$USER"   # keep it running after logout
./install.sh --uninstall              # keeps the database
```

`install.sh` ships only in the Linux headless bundles — systemd is a Linux
answer. Elsewhere, use the binary directly or Docker.

### Headless bundle — just the binary

```sh
tar -xzf summareader-sync-headless-<os>-<arch>.tar.gz
cd summareader-sync-headless-<os>-<arch>
./summareader-sync serve --http=127.0.0.1:8099 --dir=./pb_data
```

### Console bundle

```sh
# Linux
tar -xzf summareader-sync-console-linux-x64.tar.gz
./summareader-sync-console/summareader_sync_console
```

On Windows, run `summareader-sync-console-windows-x64-setup.exe`. It is not
signed, so Windows may stop it first ("Windows protected your PC"): choose
**More info**, then **Run anyway**. That is expected; see RUNNING.md.

The console carries its own copy of the server binary beside it. Nothing else
to install.

### Docker

```sh
docker compose up -d
```

Every headless bundle ships a `Dockerfile` and a `docker-compose.yml`; that
Dockerfile copies the binary rather than compiling it, so it needs no Go and no
source. From a checkout, the root `Dockerfile` compiles instead.

```sh
SYNC_BIND=10.10.20.1 SYNC_PORT=8099 docker compose up -d   # reachable from a phone
SYNC_UID=$(id -u) SYNC_GID=$(id -g) docker compose up -d   # if ./pb_data is not uid 1000
./scripts/install.sh --docker                              # from a checkout, left running
```

Data lives in `./pb_data`, bind-mounted to `/data`.

### From source (needs Go 1.26+)

```sh
git clone https://github.com/dataiza/summareader-sync-server
cd summareader-sync-server
go build -o summareader-sync .
```

```sh
./scripts/run.sh              # build and serve in the foreground
./scripts/run.sh gui          # the desktop console in front of it
./scripts/run.sh --docker     # in a container, no Go needed
./scripts/build.sh            # every platform, into dist/
```

Building the console needs Flutter — see [BUILD.md](BUILD.md).

---

## Use

### First device, and every one after it

**These are two different operations.** A library's first device spends a
one-time server code: press *Add this server to a device* in the desktop
window or on the server's web page and scan the code, or paste it, in
SummaReader on that device. The code works once, for 15 minutes, and carries
no token and no key. On a server with no screens, from a shell:

```sh
./summareader-sync first-device "My library" "Desktop" --dir=./pb_data
./summareader-sync first-device "My library" "Desktop" --dir=./pb_data --json
```

It prints a token **once** and it is not recoverable. Paste it into SummaReader
on that device.

**Every device after the first joins by scanning the pairing code of an app
that is already paired.** That code carries the key that makes the library
readable. This server has never held that key, cannot hold it, and so cannot
issue such a code.

Running `first-device` again creates a second, unrelated library — it does not
add a device.

### Serve

```sh
./summareader-sync serve --http=127.0.0.1:8099 --dir=./pb_data
./summareader-sync serve --name="Study" --no-announce
./summareader-sync version
```

`--http` is the bind address, `--dir` where the database lives. What it serves
is HTTPS, with a certificate the server makes for itself on first start; the
fingerprint it prints is what devices trust instead of an authority. See
[RUNNING.md](RUNNING.md#encryption-and-the-fingerprint), including for
`--insecure-http`, which keeps plain HTTP beside it for one release while apps
are updated.

Every flag is also an environment variable (`SUMMAREADER_HTTP`,
`SUMMAREADER_DIR`, `SUMMAREADER_NAME`, `SUMMAREADER_NO_ANNOUNCE`,
`SUMMAREADER_METRICS_TOKEN`, `SUMMAREADER_OPERATOR_TOKEN`) and a key in
`summareader-sync.json` beside the data directory. Flag beats environment beats
file. See [RUNNING.md](RUNNING.md#configuration).

`SUMMAREADER_HOLD` is seconds, and is the one setting a reverse proxy can make
you need. `/subscribe` holds a request open so a device hears about another
device in seconds rather than on its own timer; the default is 45, under the
sixty seconds proxies commonly close an idle request at. Lower it if yours is
stricter. A **negative** number switches the wait off and restores the old
answer-at-once behaviour, which is what a deployment that cannot hold a
connection at all needs — unset means the default, so the two are different
answers.

### Manage devices

```sh
./summareader-sync devices list
./summareader-sync devices rename <device-id> <name>
./summareader-sync devices revoke <device-id>    # stop it, reversibly
./summareader-sync devices resume <device-id>    # let it sync again
./summareader-sync devices remove <device-id>    # forget it; cannot be resumed
```

Flags on all of them: `--addr` (the running server), `--token` (the operator
token), `--json`.

These speak HTTPS to the running server, checked against the certificate in
the data directory (`--dir` if it is not the default), so they are run on the
server's machine; `SUMMAREADER_OPERATOR_TOKEN` must be set on both. Without it
the routes are off and the commands say so.

What a revoked or removed device already downloaded stays on it — the key is on
the device.

### The desktop console

```sh
./scripts/run.sh gui                        # from a checkout
./summareader-sync-console/summareader_sync_console --dir=./pb_data
```

![The desktop console](docs/desktop-window.png)

It starts, stops and watches the server as a child process, shows device counts
and the device list, edits the bind address, can install the systemd user unit,
and draws a one-time code that adds this server to a device. Full walkthrough:
[RUNNING.md](RUNNING.md#the-desktop-console).

### Docker

```sh
docker compose up -d
docker compose exec sync summareader-sync first-device "My library" "Desktop" --dir=/data
docker compose logs -f
```

### Kubernetes

The Helm chart is in `helm/summareader-sync/`. It serves everything, devices
and the web page, at the one address, and can get a public certificate for
it from cert-manager. Values, the pod-security requirement and first pairing
are in
[RUNNING.md](RUNNING.md#kubernetes).

### Server and devices on different networks

mDNS reaches one network segment only, so a server on another VLAN or subnet
than the devices is not discovered unless the router repeats mDNS between them.
The address itself still works when typed or scanned from a pairing code.

Turn on the repeater for both networks:

- **EdgeRouter / EdgeOS:** `set service mdns repeater interface <iface>` for each
  network, then `commit ; save`.
- **UniFi:** the Multicast DNS setting on the networks involved.
- **OPNsense / pfSense:** the `mdns-repeater` or Avahi package, with both
  interfaces selected.
- **Linux router:** `avahi-daemon` with `enable-reflector=yes` in
  `/etc/avahi/avahi-daemon.conf`.

Then check the rest:

- The router accepts its own mDNS (UDP 5353) on each interface it repeats on
  (some firewalls block traffic to the router by default), and TCP 8099 (and 443 when behind the Helm chart's Service) are
  allowed from the devices to the server.
- In Kubernetes the pod needs `hostNetwork: true` and `announce_ip` set to the
  LoadBalancer IP; the chart does both.
- In Docker the container needs `network_mode: host`, or the announcement does
  not leave the host.

Details: [Finding it on a local network](RUNNING.md#finding-it-on-a-local-network).

---

More: [BUILD.md](BUILD.md) (building) · [RUNNING.md](RUNNING.md) (running,
configuration, metrics, administration) · [docs/DESIGN.md](docs/DESIGN.md) (the
frozen five-operation protocol, and why `seq` is a counter row).

## Licence

GNU Affero General Public License, version 3 — the full text is in `LICENSE`,
and it ships inside every download.

Section 13 is the one that matters for a server: run a **modified** version
where other people can reach it over a network, and those people are entitled
to its source. Running an unmodified build puts no obligation on you.

This is not the licence SummaReader itself carries. The app is a separate,
proprietary program; it speaks to this over a network protocol and links none
of its code.
