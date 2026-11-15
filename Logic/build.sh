#!/bin/bash
# Build RAMSEY JED files for one or more board revisions with Xilinx ISE 14.7.
#
#   ./build.sh            build all variants (v1 and v2)
#   ./build.sh v2         build only v2
#
# Every variant has an ISE project. It names the sources and holds all
# synthesis and fitter settings, so this script and the ISE GUI build the same
# JED file:
#   v1  ReRamsey.xise     RAMSEY.vhd, RAMSEY_v1.ucf  original board (CLK and nAS on ordinary I/O pins)
#   v2  ReRamsey_v2.xise  RAMSEY.vhd, RAMSEY_v2.ucf  v2 board (CLK on GCK2/P23, nAS on GCK3/P27)
# To change a setting, change it in the project, not here.
#
# Results end up in Logic/RAMSEY_<variant>.jed, with the fitter report in
# Logic/build/<variant>/RAMSEY.rpt. ISE works on a copy of the project in
# Logic/build/<variant>, so the project files here stay as they are.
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
# ISE runs natively when xtclsh is on the PATH. Otherwise the script re-runs
# itself in the ISE container: with the xilinx launcher if that is on the PATH,
# else with docker and the image $ISE_IMAGE (default ise-14-7:latest).

set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
variants=("$@")
[[ ${#variants[@]} -eq 0 ]] && variants=(v1 v2)

if ! command -v xtclsh >/dev/null 2>&1; then
    cd "$here"
    if command -v xilinx >/dev/null 2>&1; then
        exec xilinx env RAMSEY_GENERICS="${RAMSEY_GENERICS:-}" ./build.sh "${variants[@]}"
    fi
    image=${ISE_IMAGE:-ise-14-7:latest}
    exec docker run --rm --platform linux/amd64 -e ISE_ENABLE_GUI=0 \
        -e RAMSEY_GENERICS -v "$here:/build" -w /build "$image" ./build.sh "${variants[@]}"
fi

for v in "${variants[@]}"; do
    proj=ReRamsey_$v.xise
    [[ $v == v1 ]] && proj=ReRamsey.xise
    [[ -f $here/$proj ]] || { echo "no ISE project $here/$proj" >&2; exit 1; }
    out="$here/build/$v"
    rm -rf "$out"
    mkdir -p "$out"
    cd "$out"

    # a copy of the project (ISE rewrites it) next to links to its sources
    cp "$here/$proj" .
    for src in $(sed -n 's/.*<file xil_pn:name="\([^"]*\)".*/\1/p' "$proj"); do
        [[ -f $here/$src ]] || { echo "$proj: no source file $src" >&2; exit 1; }
        ln -s "../../$src" "$src"
    done

    echo "=== $v: implement $proj ${RAMSEY_GENERICS:+($RAMSEY_GENERICS)}"
    if ! xtclsh "$here/run_ise_project.tcl" "$proj" -generics "${RAMSEY_GENERICS:-}" > ise.log 2>&1; then
        grep -E '^ERROR' ise.log || tail -40 ise.log
        exit 1
    fi
    grep -E '^(WARNING|ERROR)' RAMSEY.syr | grep -v -E 'HDLCompilers:|Xst:2183|Xst:647' || true

    echo "=== $v: timing"
    taengine -intstyle silent -f RAMSEY -l RAMSEY.tim > taengine.log 2>&1 || true

    cp RAMSEY.jed "$here/RAMSEY_$v.jed"

    echo "=== $v: resources"
    sed -n '/Mapped Resource Summary/,/FB1/p' RAMSEY.rpt | sed -n '3,5p'
    echo "=== $v: timing constraints"
    grep -E '^TS_' RAMSEY.tim || true
    echo "=== $v: done -> RAMSEY_$v.jed"
done
