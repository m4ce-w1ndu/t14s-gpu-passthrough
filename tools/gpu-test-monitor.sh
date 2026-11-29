#!/usr/bin/env bash
# Start win11 in passthrough mode and record a timeline of the run, so a test needs no manual polling.
#   setsid -f tools/gpu-test-monitor.sh B6 > /dev/null 2>&1    (then: tail -f logs/<test>-*.log)
# Host side, every second for DURATION s: GPU MSI-X interrupts/s (vfio).
# Guest side, every 10 s once the agent answers: GPU device status/problem code, new WATCHDOG dumps
# with their bug check code, current display mode. All lines carry +seconds since the VM start.
set -uo pipefail
cd "$(dirname "$0")/.."
TEST=${1:-test}
DURATION=${DURATION:-240}
DOM=win11
export LIBVIRT_DEFAULT_URI=qemu:///system
mkdir -p logs
LOG=logs/$TEST-$(date +%Y%m%d-%H%M%S).log
exec >>"$LOG" 2>&1

say() { printf '[%s +%3ds] %s\n' "$(date +%T)" "$(( $(date +%s) - T0 ))" "$*"; }
irqs() { awk '/vfio-msix.*0000:05:00\.0/ {for (i=2; i<NF; i++) if ($i ~ /^[0-9]+$/) s += $i} END {print s+0}' /proc/interrupts; }

GUEST_PS='$ProgressPreference="SilentlyContinue"
$d = Get-PnpDevice -PresentOnly | ? InstanceId -like "PCI\VEN_1002&DEV_1638*"
$p = (Get-PnpDeviceProperty -InstanceId $d.InstanceId DEVPKEY_Device_ProblemCode).Data
$m = Get-CimInstance Win32_VideoController | ? PNPDeviceID -like "*DEV_1638*"
"gpu=$($d.Status) problem=$p mode=$($m.CurrentHorizontalResolution)x$($m.CurrentVerticalResolution)@$($m.CurrentRefreshRate)"
$since = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
Get-ChildItem C:\Windows\LiveKernelReports -Recurse -Filter *.dmp -EA 0 | ? LastWriteTime -gt $since | Sort LastWriteTime | % {
  $b = [IO.File]::ReadAllBytes($_.FullName)
  $bc = [BitConverter]::ToUInt32($b, 0x38)
  "dump $($_.Name) at $($_.LastWriteTime.ToString("HH:mm:ss")) bugcheck=0x{0:X}" -f $bc }'

T0=$(date +%s)
say "=== $TEST: switching to gpu mode and starting $DOM"
./vm-mode.sh gpu
virsh start "$DOM" || { say "virsh start failed"; exit 1; }
T0=$(date +%s)
say "VM started (hand-over log: /var/log/t14s-gpu-handover.log)"

prev=$(irqs); agent=0; seen=""
for (( t = 1; t <= DURATION; t++ )); do
    sleep 1
    cur=$(irqs); say "irq/s=$(( cur - prev ))"; prev=$cur
    virsh domstate "$DOM" | grep -q running || { say "VM no longer running"; break; }
    if (( t % 10 == 0 )); then
        if out=$(TIMEOUT=8 timeout 9 tools/guest-ps.sh "$GUEST_PS" 2>/dev/null | grep -v -e CLIXML -e '^<Objs'); then
            (( agent )) || { say "guest agent up"; agent=1; }
            while IFS= read -r line; do
                [[ -z $line ]] && continue
                if [[ $line == dump* ]]; then grep -qxF "$line" <<<"$seen" && continue; seen+="$line"$'\n'; fi
                say "guest: $line"
            done <<<"$out"
        fi
    fi
done
say "=== monitor done (VM keeps running; shut Windows down from Start to end the test)"
