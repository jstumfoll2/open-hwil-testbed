#!/usr/bin/env bash
# Check that this machine is set up for real-time runs. Read-only: it changes
# nothing, it only reports. Exit code is the number of FAIL lines.
#
# Usage: tools/rt/check_rt.sh [RT_CPU]
#   RT_CPU  the core the executive will use (default: last CPU)
set -uo pipefail

NCPU=$(nproc --all)
RT_CPU="${1:-$((NCPU - 1))}"
FAILS=0
ok()   { printf '  [ OK ] %s\n' "$*"; }
warn() { printf '  [WARN] %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*"; FAILS=$((FAILS + 1)); }

CMDLINE=$(cat /proc/cmdline)
has_arg() { [[ " $CMDLINE " == *" $1="* ]]; }
arg_val() { tr ' ' '\n' < /proc/cmdline | sed -n "s/^$1=//p" | tail -1; }
# Expand a CPU list like "2-3,5" and test membership.
in_list() {
  local list="$1" cpu="$2" part
  IFS=',' read -ra parts <<< "${list##*,domain,}"
  for part in "${parts[@]}"; do
    part="${part##*,}"
    [[ "$part" =~ ^[0-9]+$ ]] && (( part == cpu )) && return 0
    if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      (( cpu >= BASH_REMATCH[1] && cpu <= BASH_REMATCH[2] )) && return 0
    fi
  done
  return 1
}

echo "Kernel: $(uname -r)  ($(uname -v))"
echo "CPU:    $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ //')  x$NCPU, RT core = $RT_CPU"
echo

echo "Kernel"
if [[ "$(cat /sys/kernel/realtime 2>/dev/null)" == "1" ]] || uname -v | grep -q PREEMPT_RT; then
  ok "PREEMPT_RT kernel"
else
  fail "not a PREEMPT_RT kernel (see tools/rt/build_rt_kernel.sh)"
fi
CFG="/boot/config-$(uname -r)"
if [[ -f "$CFG" ]]; then
  grep -q '^CONFIG_HZ_1000=y' "$CFG" && ok "HZ=1000" || warn "tick is not 1000 Hz ($(grep '^CONFIG_HZ=' "$CFG"))"
  grep -q '^CONFIG_NO_HZ_FULL=y' "$CFG" && ok "NO_HZ_FULL built in" || warn "NO_HZ_FULL not built in; nohz_full= will be ignored"
fi

echo "Boot parameters"
for p in isolcpus nohz_full rcu_nocbs; do
  if has_arg "$p" && in_list "$(arg_val "$p")" "$RT_CPU"; then
    ok "$p includes CPU $RT_CPU"
  else
    warn "$p does not include CPU $RT_CPU"
  fi
done
has_arg irqaffinity && ok "irqaffinity=$(arg_val irqaffinity)" || warn "irqaffinity= not set (IRQs may land on CPU $RT_CPU)"

echo "CPU $RT_CPU"
SIB="/sys/devices/system/cpu/cpu$RT_CPU/topology/thread_siblings_list"
if [[ -f "$SIB" ]]; then
  sibs=$(cat "$SIB")
  [[ "$sibs" == "$RT_CPU" ]] && ok "no SMT sibling" || warn "shares a core with CPUs $sibs (hyper-threading): isolate the sibling too or disable SMT in the BIOS"
fi
GOV="/sys/devices/system/cpu/cpu$RT_CPU/cpufreq/scaling_governor"
if [[ -f "$GOV" ]]; then
  g=$(cat "$GOV"); [[ "$g" == performance ]] && ok "governor performance" || warn "governor is '$g' (want performance)"
else
  warn "no cpufreq governor visible"
fi
deep=""
for s in /sys/devices/system/cpu/cpu"$RT_CPU"/cpuidle/state*; do
  [[ -d "$s" ]] || continue
  lat=$(cat "$s/latency"); dis=$(cat "$s/disable")
  (( lat > 20 && dis == 0 )) && deep+="$(cat "$s/name")(${lat}us) "
done
[[ -z "$deep" ]] && ok "no enabled C-state with exit latency > 20 us" \
  || warn "deep C-states enabled: $deep- limit in BIOS or boot with intel_idle.max_cstate=1 / processor.max_cstate=1"

echo "System"
if systemctl is-active --quiet irqbalance 2>/dev/null; then
  warn "irqbalance is running (sudo systemctl disable --now irqbalance)"
else
  ok "irqbalance not running"
fi
if command -v mokutil >/dev/null; then
  sb=$(mokutil --sb-state 2>&1)
  if [[ "$sb" == *"SecureBoot enabled"* ]]; then
    warn "Secure Boot is on (fine only if your RT kernel is signed)"
  elif [[ "$sb" == *"SecureBoot disabled"* ]]; then
    ok "Secure Boot off"
  else
    # RT kernels often disable EFI runtime services, so mokutil cannot read it.
    warn "Secure Boot state unknown (mokutil: ${sb%%$'\n'*})"
  fi
fi
RTPRIO=$(ulimit -r); MEMLOCK=$(ulimit -l)
[[ "$RTPRIO" != 0 ]] && ok "rtprio limit $RTPRIO" || warn "rtprio limit 0: hwil needs sudo for --rt-priority (see docs/rt-kernel.md)"
[[ "$MEMLOCK" == unlimited ]] && ok "memlock unlimited" || warn "memlock limit $MEMLOCK"
RT_RT=$(cat /proc/sys/kernel/sched_rt_runtime_us 2>/dev/null)
[[ "$RT_RT" == -1 ]] && ok "RT throttling off" || warn "RT throttling on (sched_rt_runtime_us=$RT_RT): a runaway RT task cannot hang the box, but a long frame gets cut"
command -v cyclictest >/dev/null && ok "cyclictest installed" || warn "cyclictest missing (sudo dnf install realtime-tests on Rocky/RHEL, apt install rt-tests on Debian/Ubuntu)"

echo
(( FAILS == 0 )) && echo "Result: ready ($FAILS failures)" || echo "Result: $FAILS failure(s)"
exit "$FAILS"
