#!/bin/bash
# Build RAMSEY JED files for one or more board revisions with Xilinx ISE 14.7.
#
#   ./build.sh            build all variants (v1 and v2)
#   ./build.sh v2         build only v2
#
# Every variant uses the same RAMSEY.vhd; only the pin file differs:
#   v1  RAMSEY_v1.ucf  original board (CLK and nAS on ordinary I/O pins)
#   v2  RAMSEY_v2.ucf  v2 board (CLK on GCK2/P23, nAS on GCK3/P27)
#
# Results end up in Logic/RAMSEY_<variant>.jed, with the fitter report in
# Logic/build/<variant>/RAMSEY.rpt.
#
# RAMSEY_GENERICS passes VHDL generics to XST, e.g. a build without page mode:
#   RAMSEY_GENERICS="PAGE_MODE=false" ./build.sh
#
# The design nearly fills the XC95144XL. The v1 pin file therefore places the
# buried macrocells (NET "..." LOC = "FBn" lines). If the fitter fails after a
# change to RAMSEY.vhd ("too congested to route", "cannot place signal"), or a
# timing constraint is no longer met, make a new floorplan:
#   ./floorplan.sh <variant>
#
# ISE runs natively when xst is on the PATH; otherwise the script re-runs itself
# inside the ISE docker image ($ISE_IMAGE, default ise-14-7:latest).

set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
variants=("$@")
[[ ${#variants[@]} -eq 0 ]] && variants=(v1 v2)

if ! command -v xst >/dev/null 2>&1; then
    image=${ISE_IMAGE:-ise-14-7:latest}
    exec docker run --rm --platform linux/amd64 -e ISE_ENABLE_GUI=0 \
        -e RAMSEY_GENERICS -v "$here:/build" -w /build "$image" ./build.sh "${variants[@]}"
fi

part=xc95144xl-10-TQ100

for v in "${variants[@]}"; do
    ucf="$here/RAMSEY_$v.ucf"
    [[ -f $ucf ]] || { echo "no pin file $ucf" >&2; exit 1; }
    out="$here/build/$v"
    rm -rf "$out"
    mkdir -p "$out/xst/tmp"
    cd "$out"

    echo "vhdl work \"$here/RAMSEY.vhd\"" > RAMSEY.prj
    cat > RAMSEY.xst <<EOF
set -tmpdir "xst/tmp"
set -xsthdpdir "xst"
run
-ifn RAMSEY.prj
-ifmt mixed
-ofn RAMSEY
-ofmt NGC
-p $part
-top RAMSEY
-opt_mode Area
-opt_level 1
-iuc NO
-keep_hierarchy Yes
-netlist_hierarchy As_Optimized
-rtlview No
-hierarchy_separator /
-bus_delimiter <>
-case Maintain
-verilog2001 YES
-fsm_extract YES -fsm_encoding Auto
-safe_implementation No
-mux_extract Yes
-resource_sharing YES
-iobuf YES
-pld_mp YES
-pld_xp YES
-pld_ce YES
-wysiwyg NO
-equivalent_register_removal YES
EOF
    if [[ -n ${RAMSEY_GENERICS:-} ]]; then echo "-generics {${RAMSEY_GENERICS}}" >> RAMSEY.xst; fi
    echo "=== $v: synthesis"
    xst -ifn RAMSEY.xst -ofn RAMSEY.syr > xst.log 2>&1 || { tail -40 xst.log; grep -E '^ERROR' RAMSEY.syr; exit 1; }
    grep -E '^(WARNING|ERROR)' RAMSEY.syr | grep -v -E 'HDLCompilers:|Xst:2183|Xst:647' || true

    echo "=== $v: translate"
    ngdbuild -p $part -aul -uc "$ucf" -intstyle silent RAMSEY.ngc RAMSEY.ngd > ngdbuild.log 2>&1 || { cat ngdbuild.log; exit 1; }

    echo "=== $v: fit"
    cpldfit -intstyle silent -p $part -ofmt vhdl -optimize speed -htmlrpt -loc on \
        -slew fast -init low -inputs 54 -pterms 25 -unused float -power std \
        -terminate keeper RAMSEY.ngd > cpldfit.log 2>&1 || { tail -40 cpldfit.log; exit 1; }

    echo "=== $v: timing"
    taengine -intstyle silent -f RAMSEY -l RAMSEY.tim > taengine.log 2>&1 || true

    hprep6 -s IEEE1149 -n RAMSEY -i RAMSEY > hprep6.log 2>&1 || { cat hprep6.log; exit 1; }
    cp RAMSEY.jed "$here/RAMSEY_$v.jed"

    echo "=== $v: resources"
    sed -n '/Mapped Resource Summary/,/FB1/p' RAMSEY.rpt | sed -n '3,5p'
    echo "=== $v: timing constraints"
    grep -E '^TS_' RAMSEY.tim || true
    echo "=== $v: done -> RAMSEY_$v.jed"
done
