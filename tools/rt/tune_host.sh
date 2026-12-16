#!/usr/bin/env bash
# Tune a bench PC for the real-time executive: isolate a core, pin IRQs away
# from it, set the performance governor, stop irqbalance and let the user run
# SCHED_FIFO without root.
#
# Dry run by default: prints what it would do. Pass --apply to make the
# changes (needs sudo). Kernel arguments take effect after a reboot.
#
# Usage: tools/rt/tune_host.sh [--cpus LIST] [--kernel PATH|ALL] [--user NAME] [--apply]
#   --cpus    cores to isolate (default: the last core plus its SMT sibling)
#   --kernel  kernel image to add boot args to (default: ALL installed kernels)
#   --user    user to add to the realtime group (default: $SUDO_USER or $USER)
#   --apply   actually change the system
#
# On Rocky/RHEL, `tuned-adm profile realtime` is an alternative that does the
# same isolation through tuned; see docs/rt-kernel.md. Use one or the other.
set -euo pipefail

NCPU=$(nproc --all)
LAST=$((NCPU - 1))
CPUS=""
KERNEL=ALL
RTUSER="${SUDO_USER:-${USER:-$(id -un)}}"
APPLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cpus) CPUS="$2"; shift 2 ;;
    --kernel) KERNEL="$2"; shift 2 ;;
    --user) RTUSER="$2"; shift 2 ;;
    --apply) APPLY=1; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$CPUS" ]]; then
  SIB="/sys/devices/system/cpu/cpu$LAST/topology/thread_siblings_list"
  CPUS=$(cat "$SIB" 2>/dev/null || echo "$LAST")
fi
# Housekeeping cores = everything not isolated.
HOUSE=$(python3 -c '
import sys
n, iso = int(sys.argv[1]), set()
for part in sys.argv[2].split(","):
    a, _, b = part.partition("-")
    iso.update(range(int(a), int(b or a) + 1))
print(",".join(str(c) for c in range(n) if c not in iso))' "$NCPU" "$CPUS")
[[ -n "$HOUSE" ]] || { echo "cannot isolate every core" >&2; exit 1; }

ARGS="isolcpus=nohz,domain,managed_irq,$CPUS nohz_full=$CPUS rcu_nocbs=$CPUS irqaffinity=$HOUSE"
ARGS+=" rcu_nocb_poll nosoftlockup tsc=reliable intel_pstate=passive"
ARGS+=" intel_idle.max_cstate=1 processor.max_cstate=1 skew_tick=1"

echo "Isolated cores:     $CPUS"
echo "Housekeeping cores: $HOUSE"
echo "Kernel args:        $ARGS"
echo

run() {
  echo "+ $*"
  if [[ $APPLY -eq 1 ]]; then "$@"; fi
}

# 1. Boot arguments.
if command -v grubby >/dev/null; then
  run sudo grubby --update-kernel="$KERNEL" --args="$ARGS"
elif [[ -f /etc/default/grub ]]; then
  echo "+ add to GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub: $ARGS"
  if [[ $APPLY -eq 1 ]]; then
    sudo cp /etc/default/grub /etc/default/grub.bak-hwil
    sudo sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=\"\(.*\)\"|GRUB_CMDLINE_LINUX_DEFAULT=\"\1 $ARGS\"|" /etc/default/grub
    if command -v update-grub >/dev/null; then sudo update-grub; else sudo grub2-mkconfig -o /boot/grub2/grub.cfg; fi
  fi
else
  echo "no grubby or /etc/default/grub found: add the kernel args by hand" >&2
fi

# 2. irqbalance would move IRQs back onto the isolated core.
if systemctl list-unit-files irqbalance.service >/dev/null 2>&1; then
  run sudo systemctl disable --now irqbalance
fi

# 3. Performance governor now and on every boot.
UNIT=/etc/systemd/system/hwil-cpu-performance.service
echo "+ write $UNIT (sets scaling_governor=performance at boot)"
if [[ $APPLY -eq 1 ]]; then
  sudo tee "$UNIT" >/dev/null <<'EOF'
[Unit]
Description=hwil: performance CPU governor
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo performance > "$g"; done'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  sudo systemctl daemon-reload
  sudo systemctl enable --now hwil-cpu-performance.service
fi

# 4. Real-time priority and locked memory without root.
LIMITS=/etc/security/limits.d/99-hwil-realtime.conf
run sudo groupadd -f realtime
run sudo usermod -aG realtime "$RTUSER"
echo "+ write $LIMITS"
if [[ $APPLY -eq 1 ]]; then
  printf '@realtime - rtprio 95\n@realtime - memlock unlimited\n' | sudo tee "$LIMITS" >/dev/null
fi

echo
if [[ $APPLY -eq 1 ]]; then
  echo "Done. Reboot, log in again as $RTUSER, then run tools/rt/check_rt.sh $LAST"
else
  echo "Dry run. Re-run with --apply to make these changes."
fi
