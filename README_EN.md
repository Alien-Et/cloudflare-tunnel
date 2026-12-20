# Cloudflare Tunnel (KernelSU / Magisk Module)

English | [中文](README.md)

Run Cloudflare Tunnel on your phone: auto-start on boot, always-on daemon, full management via WebUI.

## Features

- **Three modes**: Token / Account certificate / Local config, switchable in the WebUI
- **HTTP/2 pinned**: QUIC gets killed by NAT on some networks, causing 1033. DNS options: auto / Ali / Tencent / Google / Cloudflare / custom, with latency probing and automatic fallback
- **Multi-tunnel**: each tunnel has its own yml + credentials + daemon; create, delete, start, stop and manage hostnames from the WebUI, all tunnels can run simultaneously
- **Browser login**: launches the system browser from the WebUI to complete Cloudflare login; cert.pem is saved automatically. Clicking it again when already authorised just shows a notice; use "Re-authorise" to switch accounts (it clears the old certificate after a second confirmation and starts the login flow again)
- **Dedicated DNS**: the binary has the resolv.conf path `/data/adb/cloudflared/resolv.conf` compiled in; it never touches the system DNS, with automatic probing and fallback
- **No bind mounts**: the Android cross-compiled binary reads system CA certificates directly; no mount table changes, no root loss
- **Freezer-proof**: the launcher moves itself out of the app cgroup, so tunnels started from the WebUI keep running after the manager app is backgrounded (fixes 502/1033)
- **Self-healing**: restarts 5 seconds after exit; the watchdog only trusts metrics `/ready`, so idle tunnels are never killed; 1 MB log rotation
- **External credentials**: stored in `/data/adb/cloudflared/`, survives module upgrades
- **DNS cleanup**: deleting a hostname in the WebUI also removes the Cloudflare DNS record via the API
- **Tunnels page + cloud reconciliation**: a dedicated Tunnels tab centralises local tunnels. Each card stays compact (name and hostnames only) and a Details toggle expands the full UUID, target, config path, PID and origin Host inline, every field one-tap copyable. It can also sync Cloudflare's tunnel list and flag **cloud orphans** (on CF but gone locally, which squat the tunnel name) and **dead local records** (local config with no CF tunnel), with one-tap cleanup
- **DNS record self-healing**: after a tunnel is recreated the hostname often still points at the old UUID, and `route dns` fails with "record already exists" (1003). The module detects this and repoints the record to the current tunnel through the API instead of failing silently and leaving 1033/1036 behind
- **Delete confirmation sheet**: tapping Delete opens a bottom sheet that lists exactly what disappears together with the tunnel — the local config, the Cloudflare tunnel (irreversible) and the hostname DNS records — and only then runs. Deletion first runs `cleanup` to drop stale connections and retries (fixes 1022), then removes the DNS records that still point at this tunnel
- **Zone name**: the overview card shows the account's zone directly. It comes from `zone-info`, which queries the Cloudflare API once and caches the result keyed by zoneID, so polling costs no extra requests and switching accounts invalidates it automatically
- **LAN reverse proxy**: the target accepts `127.0.0.1:port`, a LAN `IP:port`, or a bare port; the WebUI can scan the local subnet for online hosts and then scan common ports with service names, preferring the root manager's busybox `nc` (2-3x faster than system toybox), or you can type the port by hand
- **Four architectures**: arm64 / arm / x86_64 / x86

## Install

1. Download the zip for your architecture from [Releases](https://github.com/Alien-Et/cloudflare-tunnel/releases)
2. Install it in KernelSU / Magisk / APatch
3. Reboot (or run `sh /data/adb/modules/cloudflare-tunnel/files/ctl.sh start`)
4. Open the module WebUI and configure

## Modes

### Token (recommended)

Cloudflare Zero Trust → Networks → Tunnels → Create a tunnel → Cloudflared, copy the token and paste it into the WebUI.

### Account certificate

Click "Browser login" in the WebUI, or run `cloudflared tunnel login` on a PC and paste the resulting cert.pem. Then create a tunnel in the WebUI (name, port, hostname optional); the config is generated and the CNAME is created automatically. Multiple tunnels can run at the same time, each with its own start/stop and hostname management.

### Local config

Import the credentials json and config.yml and run.

## Network

- **DNS**: auto by default (8 candidates probed in parallel, the two fastest are picked, re-probed and re-selected on restart). Ali / Tencent are recommended in mainland China; Google / Cloudflare are usually unreachable there and will show red in the latency test.
- **Proxy / VPN**: with a Clash-style client in fake-ip mode (`198.18.0.1/16`), `argotunnel.com` resolves to a fake address and the TLS connection is taken over, so tunnels never reach the edge and every hostname returns 1033. Set `argotunnel.com` to DIRECT and add it to `fake-ip-filter`; see `docs/05.故障排查.md`.
- **No DoH/DoT forwarding**: cloudflared 2026.12 removed `proxy-dns`; the module does not ship an extra forwarder. DNS is read from the module's own resolv.conf via a Go stdlib patch — the system `/etc` is never touched.

Settings live in `cloudflared.env`; click "Restart" to apply.

## LAN reverse proxy

The tunnel target defaults to `127.0.0.1:5244` but can point at another device on your LAN:

- Type `192.168.1.10:8080` into the target field, or just a port (meaning `127.0.0.1:port`)
- Click "Scan": it auto-detects the current Wi-Fi subnet (`192.168.1.x`, `10.0.0.x`, whatever your router uses, and never gets fooled by VPN subnets), then lists online hosts, pick one and scan common ports (about 60, labelled with service names); tap a port to fill it in
- If the port you need is not listed, type it after `IP:`
- **Hostname optional at creation**: you can create a tunnel without a hostname, in which case the ingress uses a catch-all rule straight to the target, and you can add hostnames later. Note that without a hostname there is no external entry point at all — the card shows a "no bound hostname" hint
- **Origin Host**: if the target device routes by hostname (routers, NAS boxes), forwarding the original Host back can loop and produce error 1000; fill the device IP (e.g. `192.168.31.1`) into Origin Host and cloudflared will use it when talking to the origin. Leave it empty in the normal case
- Scanning prefers the busybox `nc -z` shipped with KernelSU / Magisk / APatch and falls back to system toybox

## Directories

- Module: `/data/adb/modules/cloudflare-tunnel/`
- Data: `/data/adb/cloudflared/`

## Binary & Build

cloudflared is cross-compiled against a patched Go standard library:

- `GOOS=android` makes `crypto/x509` read `/system/etc/security/cacerts` (system roots) and `/data/misc/keychain/certs-added` (user roots) automatically
- `patches/go-resolv-path.patch` rewrites the three `/etc/resolv.conf` references in `net` to `/data/adb/cloudflared/resolv.conf`
- No mount namespace / bind mount required; root is preserved

Local build:

```bash
GOROOT=$(go env GOROOT)
patch -p0 -d "$GOROOT/src/net" < patches/go-resolv-path.patch
GOOS=android GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags '-s -w' -o bin/cloudflared-android ./cmd/cloudflared
```

## CI & Versioning

- **Tag push**: `git push origin v1.0.1` builds 1.0.1 and publishes a Release
- **Scheduled**: 4 times a day it checks the latest cloudflared release; it only builds when upstream has a new version, bumping the patch number from the latest tag; otherwise it skips
- **Manual**: `workflow_dispatch` from the Actions page, same patch bump
- **versionCode**: major×10000 + minor×100 + patch (1.0.1 → 10001)
- Already-built cloudflared versions are tracked with `cf-<version>` tags (e.g. `cf-2026.12.0`), keeping the `v*` sequence clean
- **Go version follows upstream**: before building, Go is installed from the `go` directive in cloudflared's own `go.mod` (`GOTOOLCHAIN=local` blocks silent toolchain switches), and the built binary is checked for the patched `resolv.conf` path — the build fails if it is missing
- **Per-architecture updates**: each release ships `update-<arch>.json` per architecture, and the `updateJson` in the packaged `module.prop` points at its own copy, so arm / x86 devices never download the arm64 package; a plain `update.json` pointing at arm64 is kept for older installs

## License

- Module scripts and WebUI: MIT
- cloudflared binary: Apache-2.0 (from [cloudflare/cloudflared](https://github.com/cloudflare/cloudflared))
