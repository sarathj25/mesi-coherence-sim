#!/usr/bin/env bash
# Regression for mesi_system with Verilator 5 (needs --timing support).
#
#   ./sim/regress.sh     runs the four workloads, then the injected-bug build
#
# A run passes when every read returns the golden value, the single-writer /
# multiple-reader invariant holds on every cycle, and memory is current for
# every line no cache holds dirty.
set -u
cd "$(dirname "$0")/.."
BUILD=build
mkdir -p "$BUILD"

build() {   # build <name> [extra verilator args...]
    local name=$1; shift
    verilator --binary --timing --assert -Wno-fatal -Wno-lint -Wno-style \
        --top-module tb_mesi -Mdir "$BUILD/$name" "$@" \
        rtl/mesi_system.sv tb/tb_mesi.sv -o sim > "$BUILD/$name.build.log" 2>&1 \
        || { echo "build $name failed, see $BUILD/$name.build.log"; exit 1; }
}

run() {     # run <build> <workload> [plusargs...]
    local name=$1 w=$2; shift 2
    local log="$BUILD/run_${name}_${w}.log"
    { "./$BUILD/$name/sim" +WORKLOAD="$w" "$@" > "$log" 2>&1; } 2>/dev/null
    if grep -q "RESULT:" "$log"; then
        sed -n '/-----/,/RESULT/p' "$log"
    else
        echo "RESULT: FAIL (simulation stopped at the first error)"
    fi
    if [ "$name" != clean ]; then
        echo "  first error: $(grep -m1 -o 'core [0-9].*\|SWMR violated.*\|memory stale.*' "$log")"
    fi
    echo
}

echo "Building..."
build clean
build bug_upgrade +define+MESI_BUG_UPGRADE
echo

for w in private shared_read contended mixed; do
    run clean "$w" +REQS=2000 +SEED=1
done

echo "Injected bug: BusUpgr does not invalidate the other sharers (must FAIL)"
run bug_upgrade mixed +REQS=2000 +SEED=1
