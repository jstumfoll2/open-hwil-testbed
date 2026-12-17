# Real-time Linux bench PC (M7)

This guide turns a small x86 PC into the real-time host for the testbed. It
was written for an **HP EliteDesk 600 Mini** (Intel Core i5, 16 GB RAM,
512 GB NVMe) running **Rocky Linux 9**, but every step works on any recent
x86-64 PC. Ubuntu/Debian equivalents are noted where they differ.

The plan:

1. [BIOS settings](#1-bios-settings)
2. [Install Rocky Linux 9](#2-install-rocky-linux-9)
3. [Get a PREEMPT_RT kernel](#3-get-a-preempt_rt-kernel): the packaged one (5 minutes) or build mainline (the learning path)
4. [Isolate a core and tune the host](#4-isolate-a-core-and-tune-the-host)
5. [Check and baseline](#5-check-and-baseline)
6. [Run the testbed on the RT core](#6-run-the-testbed-on-the-rt-core)

Scripts live in [`tools/rt/`](../tools/rt/):

| Script | What it does |
|---|---|
| `build_rt_kernel.sh` | Downloads a kernel.org release, verifies it, configures `PREEMPT_RT`, builds RPMs (or .debs) |
| `tune_host.sh` | Boot args for core isolation, IRQ affinity, performance governor, rtprio limits. Dry run unless `--apply` |
| `check_rt.sh` | Read-only readiness report (kernel, boot args, SMT, C-states, governor, limits) |
| `baseline.sh` | `cyclictest` idle and under `stress-ng` load, writes `summary.json` |

## 1. BIOS settings

Press **F10** at power-on for HP Computer Setup. Names vary a little between
EliteDesk generations (G2 to G9); look for:

| Setting | Where (typical) | Set to | Why |
|---|---|---|---|
| Secure Boot | Advanced > Secure Boot Configuration | **Off**, Legacy support off (UEFI only) | A self-built kernel is unsigned. Leave it on only if you use Rocky's packaged `kernel-rt` |
| Hyper-Threading | Advanced > System Options | **Off** if present (6th to 9th gen i5s have none; 10th gen and newer do) | A sibling thread shares the core's pipeline and caches |
| Turbo Boost | Advanced > System Options | Off for the most repeatable timing (optional) | Frequency changes add jitter |
| Runtime Power Management, Extended Idle Power States | Advanced > Power Management Options | **Off** | Deep C-states take tens to hundreds of microseconds to exit |
| Virtualization (VT-x / VT-d) | Advanced > System Options | Either | Not needed |
| Wake / S5 maximum power savings | Advanced > Power Management | Off | Keeps USB powered for the Pixhawk |

Write down the exact model (sticker on the bottom, or the BIOS main page) and
CPU; they go in the M7 report.

> Business PCs can have firmware **SMIs** (System Management Interrupts) that
> no kernel setting can stop. If `cyclictest` shows rare spikes of 100 us or
> more on an otherwise quiet isolated core, run the `hwlat` tracer
> (`echo hwlat > /sys/kernel/tracing/current_tracer`) to confirm, then try
> turning off HP extras in the BIOS (Sure Start, power-on diagnostics,
> Intel AMT / ME features you do not use).

## 2. Install Rocky Linux 9

1. Download the Rocky 9 x86_64 **DVD** or **minimal** ISO from
   <https://rockylinux.org/download> and check its SHA-256.
2. Write it to a USB stick (Fedora Media Writer, Rufus in DD mode, or `dd`).
3. Boot it with **F9** (HP boot menu). In the installer:
   - Software selection: **Server** or **Minimal Install** (add
     "Development Tools"). A desktop is fine for learning but adds background
     load; you can always measure with it stopped.
   - Wipe the Windows disk, automatic partitioning is fine (512 GB is plenty;
     the kernel build tree needs ~25 GB).
   - Create your user as an administrator.
4. After first boot:

```bash
sudo dnf -y update
sudo dnf -y install epel-release dnf-plugins-core git python3.12 python3.12-pip
sudo dnf config-manager --set-enabled crb rt
sudo dnf -y install realtime-tests stress-ng tuned-profiles-realtime
sudo reboot
```

The `rt` repository is Rocky's real-time repo; it carries `kernel-rt`,
`realtime-tests` (`cyclictest`; Debian calls it `rt-tests`) and the tuned real-time profile.

## 3. Get a PREEMPT_RT kernel

### Option A: Rocky's packaged kernel-rt (fast, Secure Boot friendly)

```bash
sudo dnf -y install kernel-rt kernel-rt-devel
sudo grubby --set-default "$(ls -t /boot/vmlinuz-*rt* | head -1)"
sudo reboot
uname -r        # ends in .rt...el9_x.x86_64
```

This is the RHEL 9 real-time kernel (5.14 base with RT patches), signed by
Rocky, so it boots with Secure Boot on. It is the stable reference.

### Option B: build mainline 6.18 LTS with PREEMPT_RT (the learning path)

Since Linux 6.12 the real-time code is in mainline, so a plain kernel.org
tarball plus the right config is all you need.

```bash
git clone https://github.com/jstumfoll2/open-hwil-testbed
cd open-hwil-testbed
tools/rt/build_rt_kernel.sh --install-deps --configure-only   # quick sanity check
tools/rt/build_rt_kernel.sh                                   # full build
```

What it does:

- Picks the newest **longterm** kernel from kernel.org (6.18.x in Dec 2026),
  or `--version X.Y.Z`.
- Verifies the tarball against kernel.org's `sha256sums.asc` (and the GPG
  signature if you have imported the kernel.org keys).
- Starts from the running Rocky kernel's config, so all the EliteDesk's
  hardware drivers are there.
- Turns on `PREEMPT_RT`, 1000 Hz tick, `NO_HZ_FULL`, performance governor by
  default, the `osnoise`/`timerlat` latency tracers; turns off debug info;
  clears Red Hat's signing-cert paths that are not in the kernel tree.
- Builds RPMs with `make binrpm-pkg` into `~/rt-kernel/rpms/`.

Build time on a 6-core i5 with the full Rocky config is roughly 1 to 2 hours.
`--localmodconfig` builds only the modules loaded right now and cuts that to
about 20 minutes, but **plug in every USB device you will use first**
(Pixhawk, USB-serial, USB-CAN, flash drives), or their drivers will be left
out.

Install only the kernel RPM (not `kernel-headers`, which would replace the
distro's glibc headers):

```bash
sudo dnf install ~/rt-kernel/rpms/kernel-6.18.*.rpm
sudo grubby --set-default /boot/vmlinuz-6.18.*-hwil-rt
sudo reboot
```

Keep Secure Boot off for this kernel, or sign it yourself
(`sbsign` + `mokutil --import`), which is beyond this guide.

**Rollback.** The stock and `kernel-rt` kernels stay installed. Pick one from
the GRUB menu (hold **Esc** or **Shift** at boot), then
`sudo grubby --set-default /boot/vmlinuz-<version>`. Remove the custom one with
`sudo dnf remove kernel-6.18*hwil*`.

Having both A and B installed is useful: the M7 report can compare the RHEL RT
kernel with mainline RT on the same box.

### Check

```bash
uname -v                  # contains PREEMPT_RT
```

`/sys/kernel/realtime` (prints `1`) exists only on patched kernels such as
Rocky's `kernel-rt`; mainline 6.12+ dropped it, so check `uname -v` there.
The testbed's run manifest and `check_rt.sh` accept either.

## 4. Isolate a core and tune the host

The executive runs on one isolated core; everything else (IRQs, systemd,
logging, PX4 SITL) stays on the others. On a 6-core EliteDesk that means
cores 0-4 for housekeeping and core 5 for the loop.

**Either** use the repo script (works on any distro):

```bash
tools/rt/tune_host.sh                # dry run, shows every change
tools/rt/tune_host.sh --apply        # isolates the last core by default
sudo reboot
```

It adds `isolcpus=nohz,domain,managed_irq,5 nohz_full=5 rcu_nocbs=5
irqaffinity=0-4` plus C-state limits to the kernel command line (via `grubby`),
disables `irqbalance`, sets the `performance` governor at boot, and lets the
`realtime` group use `rtprio 95` and unlimited `memlock`.

**Or** use Rocky's tuned profile, the RHEL-native way:

```bash
echo "isolated_cores=5" | sudo tee /etc/tuned/realtime-variables.conf
sudo tuned-adm profile realtime
sudo reboot
```

Do not stack both; pick one and note which in the report.

## 5. Check and baseline

```bash
tools/rt/check_rt.sh                     # expects 0 FAIL lines
sudo tools/rt/baseline.sh --duration 10m # idle + stress-ng load on the RT core
sudo tools/rt/baseline.sh --duration 1h --out m7_baseline_mainline   # for the report
```

`baseline.sh` writes `cyclictest` histograms and a `summary.json` with
average, p99, p99.99 and max wake-up latency for each phase.

What to expect for a 1 kHz frame (1000 us):

| Setup | Typical max latency |
|---|---|
| Stock kernel, no tuning | hundreds of us to several ms |
| PREEMPT_RT, no isolation | 30 to 100 us |
| PREEMPT_RT + isolated core + BIOS tuning | under 20 to 30 us on most Intel desktops |

As a reference, a cloud VM on a stock kernel measured idle max 3.3 ms with 10
of 15,000 wake-ups later than a full frame. That is the problem M7 fixes.

## 6. Run the testbed on the RT core

```bash
python3.12 -m venv .venv && . .venv/bin/activate
pip install -e ".[dev]"
hwil run scenarios/takeoff_hold_land.yaml --clock realtime --rt-priority 80 --rt-cpu 5
```

Each run's `manifest.json` records `platform.preempt_rt` and the kernel, and
`timing.csv` has per-frame lateness and overruns. The compiled executive
(`executive/`, see [timing.md](timing.md)) is the one to soak for 30 minutes
on the isolated core for the M7 jitter report.

## Verification of the scripts

`build_rt_kernel.sh` was tested in a cloud container (Dec 2026): it configured
6.18.67 from Rocky 9's own kernel config (`5.14.0-741.34.1.el9_9`) with
`PREEMPT_RT`, `HZ=1000` and `NO_HZ_FULL` all sticking, and a full
`binrpm-pkg` build produced `kernel`, `kernel-devel` and `kernel-headers`
RPMs. The resulting kernel booted under QEMU and reported
`SMP PREEMPT_RT`, with `isolcpus`/`nohz_full` taking effect. It has not yet
been run on the EliteDesk itself.
