#!/bin/bash
# Make a new floorplan for one board variant, after a change to RAMSEY.vhd
# that the fitter can no longer place ("too congested to route", "cannot
# place signal").
#
#   ./floorplan.sh v1
#
# The script removes the old NET "..." LOC = "FBn" lines from
# RAMSEY_<variant>.ucf, builds once to get the fitter report of the unplaced
# design, and then lets floorplan.py place the buried macrocells with a few
# different settings until the fitter accepts one. The new lines end up at the
# end of the pin file, and RAMSEY_<variant>.jed is built.
#
# Needs python3 here and ISE as for build.sh.

set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
v=${1:-v1}
ucf="$here/RAMSEY_$v.ucf"
[[ -f $ucf ]] || { echo "no pin file $ucf" >&2; exit 1; }
cd "$here"

plain=$(mktemp)
rpt=$(mktemp)
trap 'rm -f "$plain" "$rpt"' EXIT
grep -v -E '^NET ".*" LOC = "FB[0-9]";' "$ucf" > "$plain"

# a good fit: the fitter succeeds and all timing constraints are met (a DRAM
# output that the fitter had to buffer misses TS_DRAMCTL)
good() {
    ./build.sh "$v" > /dev/null 2>&1 && ! grep -q 'Not Met' "build/$v/RAMSEY.tim"
}

cp "$plain" "$ucf"
echo "=== $v: fit without a floorplan"
if good; then
    echo "=== $v fits without a floorplan, nothing to do"
    exit 0
fi
[[ -f build/$v/RAMSEY.rpt ]] || { echo "no fitter report, see ./build.sh $v" >&2; exit 1; }
cp "build/$v/RAMSEY.rpt" "$rpt"

# inputs per function block, random seed, product terms per function block
for try in "47 1 68" "48 2 70" "47 3 72" "48 4 72" "49 5 70" "46 6 70" "48 7 68" "49 8 72"; do
    echo "=== $v: floorplan with $try"
    # shellcheck disable=SC2086
    python3 "$here/floorplan.py" "$rpt" $try > "$plain.fp" || exit 1
    cat "$plain" "$plain.fp" > "$ucf"
    rm -f "$plain.fp"
    if good; then
        echo "=== $v: done -> RAMSEY_$v.ucf, RAMSEY_$v.jed"
        sed -n '/Mapped Resource Summary/,/FB1/p' "build/$v/RAMSEY.rpt" | sed -n '3,5p'
        exit 0
    fi
done

cp "$plain" "$ucf"
echo "=== $v: no floorplan found, the pin file has no floorplan now" >&2
exit 1
