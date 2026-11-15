#!/bin/bash
# Post-fit timing simulation: runs tb_ramsey.vhd against the fitted netlist of
# one variant (after ./build.sh) with worst-case (max) delays from the SDF.
#   ./run_postfit.sh v2 [generic=value ...]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
if ! command -v fuse >/dev/null 2>&1; then
    image=${ISE_IMAGE:-ise-14-7:latest}
    logic=$(cd "$here/.." && pwd)
    exec docker run --rm --platform linux/amd64 -e ISE_ENABLE_GUI=0 -e VCD_NS \
        -v "$logic:/build" -w /build/sim "$image" ./run_postfit.sh "$@"
fi
v=${1:-v2}; shift || true
bld="$here/../build/$v"
[[ -f $bld/RAMSEY.vm6 ]] || { echo "run ./build.sh $v first" >&2; exit 1; }
gen=()
for g in "$@"; do gen+=(-generic_top "$g"); done
work=$(mktemp -d)
( cd "$bld" && tsim -intstyle silent RAMSEY RAMSEY.nga > /dev/null &&
  netgen -intstyle silent -ofmt vhdl -sim -w RAMSEY.nga "$work/RAMSEY_timesim.vhd" > /dev/null )
cp "$here/tb_ramsey.vhd" "$work/"
cd "$work"
# the fitted netlist drops the unused ports; wrap it in the full RAMSEY entity
sed -i -e 's/^entity RAMSEY is/entity RAMSEY_fit is/' -e 's/^end RAMSEY;/end RAMSEY_fit;/' \
       -e 's/^architecture STRUCTURE of RAMSEY is/architecture STRUCTURE of RAMSEY_fit is/' RAMSEY_timesim.vhd
# instance names ending in "_" are extended identifiers in VHDL but plain in
# the SDF, so ISim cannot match them; give them a legal name in both files
perl -pi -e 's/^(\s+)\\(\w+_)\\ : X_/$1$2x : X_/' RAMSEY_timesim.vhd
perl -pi -e 's/\(INSTANCE (\w+_)\)/(INSTANCE $1x)/' RAMSEY_timesim.sdf
cat > wrap.vhd <<'WRAP'
library IEEE; use IEEE.STD_LOGIC_1164.ALL;
entity RAMSEY is
    Generic ( PAGE_MODE : boolean := false );   -- fixed at build time, ignored here
    Port ( A : inout std_logic_vector(31 downto 0); FC : inout std_logic_vector(2 downto 0);
           SIZE : inout std_logic_vector(1 downto 0); nOWN, nAS, RW : in std_logic;
           D : inout std_logic_vector(7 downto 0); RSIZE, PWRUP, CLK, CLK90 : in std_logic;
           CLK_GEN_OUT : out std_logic; CLK_GEN_IN, nCBREQ : in std_logic;
           nDSACK0 : inout std_logic; nDISRAM, SPEED : in std_logic; nWE : out std_logic;
           nSTERMIO : inout std_logic; nCBACK, nBUFEN : out std_logic;
           CAS, RAS : out std_logic_vector(3 downto 0); MA : out std_logic_vector(9 downto 0));
end RAMSEY;
architecture wrap of RAMSEY is
begin
    fit: entity work.RAMSEY_fit port map (CLK => CLK, nOWN => nOWN, nAS => nAS, RW => RW,
        PWRUP => PWRUP, RSIZE => RSIZE, SPEED => SPEED, nDISRAM => nDISRAM, nCBREQ => nCBREQ,
        nCBACK => nCBACK, nSTERMIO => nSTERMIO, nWE => nWE, nDSACK0 => nDSACK0,
        CLK_GEN_OUT => CLK_GEN_OUT, nBUFEN => nBUFEN, A => A, D => D, RAS => RAS, CAS => CAS,
        SIZE => SIZE, FC => FC, MA => MA);
end wrap;
WRAP
vhpcomp -work work RAMSEY_timesim.vhd wrap.vhd tb_ramsey.vhd > comp.log 2>&1 || { grep -E 'ERROR' comp.log; exit 1; }
fuse -top work.tb_ramsey -L simprim "${gen[@]}" -o tb.exe > fuse.log 2>&1 || { grep -E 'ERROR' fuse.log; exit 1; }
if [[ -n ${VCD_NS:-} ]]; then   # dump the top level signals to sim/postfit.vcd
    printf 'vcd dumpfile postfit.vcd\nvcd dumpvars -m /tb_ramsey -l 1\nvcd dumpvars -m /tb_ramsey/dut/fit -l 1\nrun %s ns\nvcd dumpflush\nquit\n' "$VCD_NS" > run.tcl
else
    printf 'run all\nquit\n' > run.tcl
fi
./tb.exe -sdfmax /tb_ramsey/dut/fit="$work/RAMSEY_timesim.sdf" -tclbatch run.tcl > sim.log 2>&1 || true
grep -E 'ERROR|TIMING|MARGIN|TB RESULT|Warning: .*aliasing|SDF|[Vv][Ii][Oo][Ll][Aa][Tt][Ii][Oo][Nn]' sim.log | grep -v Security \
    | sed -e 's/ (\/tb_ramsey\/)//' | uniq -c | sed 's/^ *1 //'
if [[ -n ${VCD_NS:-} ]]; then cp postfit.vcd "$here/"; fi
