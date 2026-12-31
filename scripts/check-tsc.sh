#!/bin/bash
# Check under KVM that all vCPUs of an x86 guest have the same time stamp
# counter (TSC) after a start or a reset, and that it stands still while the VM
# is stopped:
#   scripts/check-tsc.sh OUTDIR
# Runs the built archive's QEMU with four vCPUs that only halt, and reads KVM's
# TSC offset of each with tests/kvm-tsc.c. That also makes the host stall at the
# worst moments, and KVM refuse to move a TSC. Needs access to /dev/kvm, Linux
# 5.16 or later, and a C compiler.
set -euo pipefail

[ $# = 1 ] || { echo "usage: $0 OUTDIR" >&2; exit 2; }
repo=$(cd "$(dirname "$0")/.." && pwd)
dir=$(mktemp -d)
trap 'kill ${pid:-} 2>/dev/null || true; wait; rm -rf "$dir"' EXIT
tar -C "$dir" --strip-components=1 -xzf "$(ls "$1"/ogvm-qemu-*-linux-x86_64.tar.gz)"
cc -shared -fPIC -O2 -Wall -Werror -o "$dir/kvm-tsc.so" "$repo/tests/kvm-tsc.c"
head -c 65536 /dev/zero | tr '\0' '\364' >"$dir/bios" # hlt, again and again
touch "$dir/log"

fail() { echo "$1" >&2; cat "$dir/log" "$dir/err" >&2; exit 1; }
now() { # the host's uptime in hundredths of a second
	local up
	read -r up _ </proc/uptime
	echo "${up/./}"
}
hear() { # TEXT: reads what QEMU says up to TEXT
	local line
	while read -r -t 60 line <&4; do
		[[ $line != *'"error"'* ]] || fail "QEMU says $line"
		[[ $line != *"$1"* ]] || return 0
	done
	fail "QEMU did not say $1"
}
qmp() { # COMMAND [EVENT]: QEMU does it from $began to $ended
	began=$(now)
	echo "{\"execute\": \"$1\", \"id\": \"$1\"}" >&3
	hear "\"${2:-$1}\""
	ended=$(now)
}
reset() { # QEMU sends the event during the reset. It reads the next command after it.
	qmp system_reset RESET
	local start=$began
	qmp query-status
	began=$start
}
offset=
same() { # WHEN: all four vCPUs have the TSC offset $offset. It was $before.
	before=$offset
	offset=$(awk '{ last[$1] = $2 } END { for (vcpu = 0; vcpu < 4; vcpu++) print last[vcpu] }' "$dir/log" | sort -u)
	[[ $offset =~ ^-?[0-9]+$ ]] || fail "$1: the vCPUs' TSCs differ"
	echo "$1: all vCPUs have the same TSC"
}
moved() { # STALL: the TSC went back by as much as it had counted since $since, which includes STALL
	local low=$((began - since[1] + $1)) high=$((ended - since[0])) back
	back=$(((before - offset) / (10 * $(awk '{ print $3; exit }' "$dir/log"))))
	((back >= low - 2 && back <= high + 2)) || fail "the TSC went back by $back hundredths of a second instead of $low to $high"
}

start=$(now)
coproc env TSC_LOG="$dir/log" TSC_REFUSE="$dir/refuse" LD_PRELOAD="$dir/kvm-tsc.so" timeout -k 5 120 \
	"$dir/bin/qemu-system-x86_64" -M pc-q35-8.2 -accel kvm -smp 4 -m 256 -bios "$dir/bios" \
	-display none -nodefaults -qmp stdio 2>"$dir/err"
pid=$COPROC_PID
exec 3>&"${COPROC[1]}" 4<&"${COPROC[0]}"
hear '"QMP"'
qmp qmp_capabilities
same "after the start"

since=("$start" "$ended")
sleep 2 # Within a second, KVM would take a reset for the same start.
reset
same "after a reset"
moved 0

since=("$began" "$ended")
qmp stop
sleep 2
reset
same "after a reset while the VM is stopped"
moved 0

since=("$began" "$ended")
qmp cont
same "after going on from there"
moved 150

sleep 1 # so that the TSC has got far enough to tell this stop from all the time
qmp stop
since=("$began" "$ended")
sleep 1
qmp cont
same "after a stop of a second"
moved 0

touch "$dir/refuse"
qmp stop
qmp cont
same "after a stop at which KVM refused to move a TSC"
[ ! -e "$dir/refuse" ] && [ "$offset" = "$before" ] && grep -q 'warning: .*TSC' "$dir/err" || fail "expected no TSC to move, and a warning"

qmp quit
wait "$pid" || fail "QEMU failed"
