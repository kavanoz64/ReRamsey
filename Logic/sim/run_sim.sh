#!/bin/bash
# Run the RAMSEY testbench with ISim from Xilinx ISE 14.7 (docker image if
# ISE is not installed).
#   ./run_sim.sh [vhdl file] [generic=value ...]
# Example: ./run_sim.sh ../RAMSEY.vhd TCLK_NS=60 RSPEED=0
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
if ! command -v fuse >/dev/null 2>&1; then
    image=${ISE_IMAGE:-ise-14-7:latest}
    logic=$(cd "$here/.." && pwd)
    exec docker run --rm --platform linux/amd64 -e ISE_ENABLE_GUI=0 \
        -v "$logic:/build" -w /build/sim "$image" ./run_sim.sh "$@"
fi
dut=${1:-../RAMSEY.vhd}; shift || true
gen=()
for g in "$@"; do gen+=(-generic_top "$g"); done
gen+=(-generic_top "KICK=1")
work=$(mktemp -d)
cp "$dut" "$work/dut.vhd"
cp "$here/tb_ramsey.vhd" "$work/"
cd "$work"
vhpcomp -work work dut.vhd tb_ramsey.vhd > comp.log 2>&1 || { grep -E 'ERROR|Error' comp.log; exit 1; }
fuse -top work.tb_ramsey "${gen[@]}" -o tb.exe > fuse.log 2>&1 || { grep -E 'ERROR|Error' fuse.log; exit 1; }
# The six unused codes of the DRAM state machine: when the testbench sets
# kick_s(n), put the state machine into code n. It keeps that value until
# its next clock edge.
{
    n=1
    for code in 0010 0101 1001 1011 1101 1111; do
        echo "isim condition add {/tb_ramsey/kick_s($n) == 1} {put /tb_ramsey/dut/state $code -radix bin}"
        n=$((n + 1))
    done
    # a condition that fires ends the run command: one more for each
    printf 'run all\nrun all\nrun all\nrun all\nrun all\nrun all\nrun all\nquit\n'
} > run.tcl
./tb.exe -tclbatch run.tcl > sim.log 2>&1 || true
grep -E 'ERROR|TIMING|MARGIN|TB RESULT|Warning: .*aliasing' sim.log | sed -e 's/^at [0-9.]* [a-z]*(.*): //' | uniq -c | sed 's/^ *1 //'
