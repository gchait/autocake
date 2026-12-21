# autocake

Tunes [cake](https://www.bufferbloat.net/projects/codel/wiki/Cake/) for a Linux machine
on Wi-Fi. It measures the link, finds the highest bandwidth cap that keeps latency under
load close to idle latency, applies it and checks it again. It takes no flags or
settings.

## Why

[Bufferbloat](https://www.bufferbloat.net/) is the latency spike when a buffer along the
path fills up under load: pages stall and calls stutter even with enough bandwidth. A
smart queue like `cake` fixes it, but only with a cap just below the link's real
capacity. Too high and the queue still builds upstream of `cake`, too low and bandwidth
is wasted. On Wi-Fi the right cap moves with signal, channel contention and access point
load, so a cap set by hand drifts.

## Install

On Arch, from the [AUR](https://aur.archlinux.org/packages/autocake):

```bash
yay -S autocake
```

On other distributions with systemd, into `/usr/local`:

```bash
curl -fsSL https://raw.githubusercontent.com/gchait/autocake/main/install.sh | sudo bash
```

From source:

```bash
git clone https://github.com/gchait/autocake.git
cd autocake
sudo make install
```

Each installs `autocake`, an `autocake-off` symlink to it and an `autocake.service`
unit, which is left disabled. The AUR package uses `/usr/bin` and
`/usr/lib/systemd/system`, where systemd expects units a distribution ships, and the
other two use `/usr/local/bin` and `/etc/systemd/system`, since no package manager
tracks them.

## Usage

```bash
sudo autocake      # measure and apply
sudo autocake-off  # remove the shaping
```

`autocake` runs `sudo` itself when needed. `cake` settings don't survive a reboot, so
run it again after booting, or whenever the network changes. A run that fails or is
interrupted removes whatever it applied.

To measure and apply on every boot instead:

```bash
sudo systemctl enable --now autocake.service
journalctl -u autocake.service -f   # follow the run
```

The unit runs once per boot after the network is online, and `systemctl stop` or
`disable --now` removes the shaping. There is no timer, because a run in the middle of a
session would compete with the traffic it shapes.

## Uninstall

```bash
# AUR
sudo pacman -R autocake

# install.sh
curl -fsSL https://raw.githubusercontent.com/gchait/autocake/main/install.sh | sudo bash -s -- uninstall

# from source
sudo make uninstall
```

## Requirements

Linux with systemd, glibc and GNU coreutils. Recent Arch, Ubuntu 22.04 and later, and
Fedora 38 and later have everything. BusyBox systems such as Alpine without `coreutils`
don't work, because the curl version check uses `sort -V`.

| Component    | Version | Why                           |
| ------------ | ------- | ----------------------------- |
| Linux kernel | 4.19+   | `sch_cake`                    |
| iproute2     | 4.19+   | `cake` in `tc`                |
| curl         | 7.36+   | `--next`, for latency samples |
| bash         | 3.1+    | `+=` on arrays                |

It also uses `tc`, `ip`, `awk`, `head`, `sort`, `flock` and `modprobe`. `install.sh`
also needs `curl`, `make`, `tar`, `sed` and `install`. At startup `autocake` attaches a
`cake` qdisc to `lo` and checks the curl version, and stops with an error if either
fails.

## How it works

1. Waits up to 60 seconds for a default route and takes its interface. If that isn't
   Wi-Fi, it exits without shaping.
2. Picks the first latency endpoint that answers: Google's `generate_204`, Firefox's and
   Apple's captive portal checks, then Cloudflare. The connectivity checks come first
   because they are built for frequent polling.
3. Measures idle latency in several bursts and takes the median burst's P75 and jitter
   (P95 minus P25), so one unusually clean or noisy burst doesn't set the threshold.
4. Sets the targets: loaded P75 within idle P75 plus twice the idle jitter, clamped to 8
   to 25 ms, and loaded jitter within Cloudflare's "Great" 30 ms, unless idle jitter is
   already above that.
5. Measures throughput with up to three parallel streams each way, spread over the
   download mirrors that answer: Cloudflare, OVH, Hetzner, Linode, Vultr and Scaleway.
   They are six separate operators, so one rate limit or outage can't skew the result.
   Each mirror gets at most one stream, because Cloudflare returns 429 under two.
6. Tests the link unshaped under load in both directions, and stops there if it already
   meets both targets.
7. Tries caps of 92, 80, 65, 50 and 35% of the measured bandwidth and keeps the first
   that passes. It skips download caps below 100 Mbit, Cloudflare's "Great" for
   streaming, when the link has room above that.
8. Binary-searches upward between the passing cap and the next one that failed.
9. Tests the chosen cap again. If it fails, it falls back to the first pass's cap, or 5
   points lower, and keeps that if it passes twice.
10. If no cap passes, applies the one with the lowest latency, as long as it cut
    unshaped P75 by more than a third.
11. Labels the result high, medium or low confidence from the idle jitter, the number of
    mirrors, how far the recheck moved and whether a fallback was used.

## Limitations

- It shapes one machine on Wi-Fi. For a router, a wired link or DSL and cable overhead,
  use [sqm-scripts](https://github.com/tohojo/sqm-scripts).
- A VPN default route such as `tun0` or `wg0` isn't Wi-Fi, so `autocake` exits without
  shaping.
- It needs the endpoints in steps 2 and 5. Cloudflare is blocked in some regions,
  mainland China among them, and with every endpoint blocked it can't run.
- HTTP latency is noisier than ICMP, so a very noisy link can get a worse cap. Running
  it again measures again.
- The cap fits the link as it was during the run. Through an extender especially, the
  best cap can change a lot from one run to the next.
